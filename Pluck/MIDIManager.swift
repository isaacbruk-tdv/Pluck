import Foundation
import AVFoundation
import AudioToolbox
import CoreMIDI
import CoreAudioKit
import AppKit
import UniformTypeIdentifiers
import os

/// User-selected MIDI input routing mode persisted in `UserDefaults`.
public enum MIDISelection: Equatable, Hashable, Sendable {
    case allDevices
    case virtualPort
    case device(uniqueID: MIDIUniqueID, name: String)
    case off

    public var displayName: String {
        switch self {
        case .allDevices:
            return "All Devices"
        case .virtualPort:
            return "Pluck (Virtual)"
        case .device(_, let name):
            return name
        case .off:
            return "Off"
        }
    }
}

/// Whether MIDI currently reaches the hosted Audio Unit, as reported by `MIDISink`.
public enum MIDIForwardingState: Equatable, Sendable {
    case off
    case engineStopped
    case noPluginMIDI
    case forwarding

    /// Wording used in `Help → Copy Audio Diagnostics`.
    public var diagnosticsLabel: String {
        switch self {
        case .off: return "Off"
        case .engineStopped: return "Paused (Engine Stopped)"
        case .noPluginMIDI: return "No Plugin MIDI Block"
        case .forwarding: return "Active"
        }
    }
}

/// Visual state for the title-bar MIDI activity dot.
public enum MIDILEDState: Equatable, Sendable {
    case idle
    case forwarded
    case pluckAction
    case engineStopped
}

/// Human-readable MIDI event entry shown in the MIDI tooltip and Monitor log.
public struct MIDIMonitorEntry: Identifiable, Equatable, Sendable {
    public let id: UInt64
    public let timestamp: Date
    public let sourceName: String
    public let message: MIDIMessage
    public let delivery: MIDIDeliveryStatus
    public let matchedAction: PluckMIDIAction?

    public init(
        id: UInt64,
        timestamp: Date,
        sourceName: String,
        message: MIDIMessage,
        delivery: MIDIDeliveryStatus,
        matchedAction: PluckMIDIAction? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.sourceName = sourceName
        self.message = message
        self.delivery = delivery
        self.matchedAction = matchedAction
    }

    public var formattedTimestamp: String {
        Self.timeFormatter.string(from: timestamp)
    }

    public var compactTimestamp: String {
        Self.compactTimeFormatter.string(from: timestamp)
    }

    /// Context-aware delivery badge text (e.g., `"Pluck: Mute"`, `"Pluck + Helix"`, `"Learned: Bypass"`).
    public var deliveryBadgeLabel: String {
        switch delivery {
        case .pluckControl:
            return matchedAction.map { "Pluck: \($0.shortLogLabel)" } ?? "Pluck"
        case .learned:
            return matchedAction.map { "Learned: \($0.shortLogLabel)" } ?? "Learned"
        case .pluckConsumedRelease:
            let reason: String
            switch message.statusType {
            case 0xB0:
                reason = "val < 64"
            case 0x80, 0x90:
                reason = "Note Off"
            default:
                reason = "unsupported"
            }
            return matchedAction.map { "Ignored: \($0.shortLogLabel) (\(reason))" } ?? "Ignored (\(reason))"
        default:
            return delivery.label
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private static let compactTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

/// Outcome returned by `MIDISink.process(_:origin:)` for real-time callbacks.
struct MIDISinkDecision: Equatable, Sendable {
    let delivery: MIDIDeliveryStatus
    let matchedActionTag: UInt8
    let triggerIntent: MIDITriggerIntent
    let isLearnCapture: Bool
    /// What a mapped button sent instead of the message that came in.
    var converted: MIDIMessage? = nil
}

/// Thread-safe bridge between real-time CoreMIDI callbacks, Pluck Control mappings,
/// MIDI Learn capture, and the active Audio Unit's MIDI schedule block.
///
/// Holding `UnfairLock` across the `<1 µs` lock-free `scheduleMIDIEventBlock` invocation ensures
/// `clearEngineActive()` on `audioQueue` cannot race with or tear down an AU mid-delivery.
final class MIDISink: @unchecked Sendable {
    private let lock = UnfairLock()
    private var scheduleBlock: AUScheduleMIDIEventBlock?
    private var auxScheduleBlock: AUScheduleMIDIEventBlock?
    private var auxChannel: Int?
    private var auxLevelHandler: (@Sendable (UInt8) -> Void)?
    private var isEngineRunning: Bool = false
    private var acceptHardware: Bool = true
    private var acceptVirtual: Bool = true
    private var controlMappings: [(PluckMIDIAction, MIDIControlBinding)] = []
    private var learningAction: PluckMIDIAction? = nil
    private var learnGeneration: UInt64 = 0
    private var pendingLearnCapture: (generation: UInt64, action: PluckMIDIAction, binding: MIDIControlBinding)? = nil
    private var routes = MIDIRouteBank()
    private var parameters: [String: ParameterHandle] = [:]
    private var isLearningRoute = false
    private var pendingRoute: MIDIRoute?

    func setEngineActive(scheduleBlock: AUScheduleMIDIEventBlock?, auxScheduleBlock: AUScheduleMIDIEventBlock? = nil) {
        lock.withLock {
            self.scheduleBlock = scheduleBlock
            self.auxScheduleBlock = auxScheduleBlock
            self.isEngineRunning = true
        }
    }

    func clearEngineActive() {
        lock.withLock {
            self.scheduleBlock = nil
            self.auxScheduleBlock = nil
            self.isEngineRunning = false
        }
    }

    /// Routes one MIDI channel to the aux plugin instead of Helix (`nil` sends everything to Helix).
    func setAuxChannel(_ channel: Int?) {
        lock.withLock { self.auxChannel = channel }
    }

    func setAuxLevelHandler(_ handler: @escaping @Sendable (UInt8) -> Void) {
        lock.withLock { self.auxLevelHandler = handler }
    }

    func setRouting(acceptHardware: Bool, acceptVirtual: Bool) {
        lock.withLock {
            self.acceptHardware = acceptHardware
            self.acceptVirtual = acceptVirtual
        }
    }

    func setControlMappings(_ mappings: [PluckMIDIAction: MIDIControlBinding]) {
        let ordered: [(PluckMIDIAction, MIDIControlBinding)] = PluckMIDIAction.allCases.compactMap { action in
            guard let binding = mappings[action] else { return nil }
            return (action, binding)
        }
        lock.withLock {
            self.controlMappings = ordered
        }
    }

    func setRoutes(_ newRoutes: [MIDIRoute]) {
        lock.withLock { self.routes.set(newRoutes) }
    }

    func setParameters(_ newParameters: [String: ParameterHandle]) {
        lock.withLock { self.parameters = newParameters }
    }

    /// Sends one target by itself, for Helix to learn it or to check it. False while the engine is stopped.
    func send(_ target: MIDIRouteTarget, channel: Int, position: Double) -> Bool {
        var changes: [(ParameterHandle, Double)] = []
        let status = lock.withLock { deliverLocked([target], channel: channel, position: position, changes: &changes).status }
        for (handle, value) in changes { handle.set(value) }
        return status == .forwarded
    }

    func beginRouteLearn() {
        lock.withLock {
            self.learningAction = nil
            self.pendingLearnCapture = nil
            self.pendingRoute = nil
            self.isLearningRoute = true
        }
    }

    func takePendingRoute() -> MIDIRoute? {
        lock.withLock {
            let route = pendingRoute
            pendingRoute = nil
            return route
        }
    }

    func beginLearn(for action: PluckMIDIAction, generation: UInt64) {
        lock.withLock {
            self.isLearningRoute = false
            self.pendingRoute = nil
            self.learningAction = action
            self.learnGeneration = generation
            self.pendingLearnCapture = nil
        }
    }

    func cancelLearn() {
        lock.withLock {
            self.learningAction = nil
            self.pendingLearnCapture = nil
            self.isLearningRoute = false
            self.pendingRoute = nil
        }
    }

    func hasPendingLearnCapture() -> Bool {
        lock.withLock { pendingLearnCapture != nil || pendingRoute != nil }
    }

    func takePendingLearnCapture() -> (generation: UInt64, action: PluckMIDIAction, binding: MIDIControlBinding)? {
        lock.withLock {
            let capture = pendingLearnCapture
            pendingLearnCapture = nil
            return capture
        }
    }

    func forwardingState() -> MIDIForwardingState {
        lock.withLock {
            if !acceptHardware && !acceptVirtual {
                return .off
            }
            if !isEngineRunning {
                return .engineStopped
            }
            return scheduleBlock != nil ? .forwarding : .noPluginMIDI
        }
    }

    /// Processes a MIDI 1.0 Channel Voice message against routing, active Learn, Pluck Control
    /// mappings, and the Audio Unit sink.
    func process(_ message: MIDIMessage, origin: MIDISourceOrigin) -> MIDISinkDecision {
        var changes: [(ParameterHandle, Double)] = []
        let decision = processLocked(message, origin: origin, changes: &changes)
        // Outside the lock, because a plugin may do more than store the value.
        for (handle, value) in changes { handle.set(value) }
        return decision
    }

    private func processLocked(
        _ message: MIDIMessage,
        origin: MIDISourceOrigin,
        changes: inout [(ParameterHandle, Double)]
    ) -> MIDISinkDecision {
        lock.withLock {
            switch origin {
            case .hardware:
                guard acceptHardware else {
                    return MIDISinkDecision(delivery: .muted, matchedActionTag: 0, triggerIntent: .none, isLearnCapture: false)
                }
            case .virtualPort:
                guard acceptVirtual else {
                    return MIDISinkDecision(delivery: .muted, matchedActionTag: 0, triggerIntent: .none, isLearnCapture: false)
                }
            case .testSender:
                break
            }

            if origin != .testSender {
                if isLearningRoute, let binding = MIDIControlBinding.fromLearnCandidate(message) {
                    pendingRoute = MIDIRoute(
                        source: binding,
                        pressesWithZero: binding.kind == .controlChange && message.data2 == 0
                    )
                    isLearningRoute = false
                    return MIDISinkDecision(delivery: .learned, matchedActionTag: 0, triggerIntent: .none, isLearnCapture: true)
                }
                // Active MIDI Learn captures the first valid press/trigger without forwarding to Helix.
                if let targetAction = learningAction {
                    if var binding = MIDIControlBinding.fromLearnCandidate(message),
                       !targetAction.isContinuous || binding.kind == .controlChange {
                        // Or letting go of a momentary button would count as another tap.
                        if targetAction == .tapTempo, binding.kind == .controlChange, message.data2 >= 64 {
                            binding.triggerMode = .toggleHigh
                        }
                        pendingLearnCapture = (learnGeneration, targetAction, binding)
                        learningAction = nil
                        return MIDISinkDecision(
                            delivery: .learned,
                            matchedActionTag: targetAction.rawTag,
                            triggerIntent: .none,
                            isLearnCapture: true
                        )
                    }
                    return MIDISinkDecision(
                        delivery: .pluckConsumedRelease,
                        matchedActionTag: targetAction.rawTag,
                        triggerIntent: .none,
                        isLearnCapture: false
                    )
                }
            }

            // Match learned Pluck Control bindings before forwarding to Helix (also applies to Test MIDI).
            for (action, binding) in controlMappings where binding.matches(message) {
                let intent: MIDITriggerIntent
                if action.isContinuous {
                    // Applied here, on the CoreMIDI thread, so a pedal sweep stays smooth.
                    auxLevelHandler?(message.data2)
                    intent = .setOn
                } else {
                    intent = binding.evaluate(message)
                }
                if binding.passThroughToHelix {
                    let auStatus = deliverLocked(message)
                    if intent != .none {
                        return MIDISinkDecision(
                            delivery: auStatus == .forwarded ? .pluckAndHelix : .pluckControl,
                            matchedActionTag: action.rawTag,
                            triggerIntent: intent,
                            isLearnCapture: false
                        )
                    }
                    return MIDISinkDecision(
                        delivery: auStatus,
                        matchedActionTag: 0,
                        triggerIntent: .none,
                        isLearnCapture: false
                    )
                } else {
                    if intent != .none {
                        return MIDISinkDecision(
                            delivery: .pluckControl,
                            matchedActionTag: action.rawTag,
                            triggerIntent: intent,
                            isLearnCapture: false
                        )
                    }
                    return MIDISinkDecision(
                        delivery: .pluckConsumedRelease,
                        matchedActionTag: action.rawTag,
                        triggerIntent: .none,
                        isLearnCapture: false
                    )
                }
            }

            if let index = routes.index(for: message) {
                guard let position = routes.position(at: index, for: message, now: DispatchTime.now().uptimeNanoseconds) else {
                    return MIDISinkDecision(delivery: .pluckConsumedRelease, matchedActionTag: 0, triggerIntent: .none, isLearnCapture: false)
                }
                let result = deliverLocked(
                    routes.targets(at: index), channel: message.channel, position: position, changes: &changes
                )
                // A press that never reached a plugin must not count, or the next one would be backwards.
                if result.status == .forwarded { routes.confirm(at: index, position: position) }
                return MIDISinkDecision(
                    delivery: result.status, matchedActionTag: 0, triggerIntent: .none, isLearnCapture: false,
                    converted: result.message
                )
            }

            let status = deliverLocked(message)
            return MIDISinkDecision(delivery: status, matchedActionTag: 0, triggerIntent: .none, isLearnCapture: false)
        }
    }

    /// Sends every target its value: CCs at once, parameters through `changes`.
    private func deliverLocked(
        _ targets: [MIDIRouteTarget],
        channel: Int,
        position: Double,
        changes: inout [(ParameterHandle, Double)]
    ) -> (status: MIDIDeliveryStatus, message: MIDIMessage?) {
        guard isEngineRunning else { return (.engineStopped, nil) }
        var status = MIDIDeliveryStatus.noPluginMIDI
        var first: MIDIMessage?
        for target in targets {
            let value = target.value(at: position)
            switch target.destination {
            case .controlChange(let controller):
                let message = MIDIMessage.controlChange(
                    channel: channel, controller: controller, value: UInt8((value * 127).rounded())
                )
                if deliverLocked(message) == .forwarded { status = .forwarded }
                first = first ?? message
            case .parameter(let plugin, let address, _):
                if let handle = parameters[PluginParameter(plugin: plugin, address: address, name: "").id] {
                    changes.append((handle, value))
                    status = .forwarded
                }
            }
        }
        return (status, first)
    }

    private func deliverLocked(_ message: MIDIMessage) -> MIDIDeliveryStatus {
        guard isEngineRunning else { return .engineStopped }
        let target = message.channel == auxChannel ? auxScheduleBlock : scheduleBlock
        guard let block = target else { return .noPluginMIDI }

        var bytes: (UInt8, UInt8, UInt8) = (message.status, message.data1, message.data2)
        withUnsafeBytes(of: &bytes) { rawBuffer in
            if let basePtr = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                block(AUEventSampleTimeImmediate, 0, Int(message.byteCount), basePtr)
            }
        }
        return .forwarded
    }
}

/// Isolated observable model for live MIDI indicator and Monitor log updates.
/// Kept separate from `MIDIManager` so rapid expression-pedal sweeps do not re-render `ContentView`.
@MainActor
public final class MIDIActivityModel: ObservableObject {
    public static let maxHistoryCount = 50

    @Published public private(set) var lastEvent: MIDIMonitorEntry? = nil
    @Published public private(set) var recentEvents: [MIDIMonitorEntry] = []
    @Published public private(set) var activeLEDState: MIDILEDState = .idle

    public init() {}

    func record(entries: [MIDIMonitorEntry], shouldBlink: Bool) {
        guard !entries.isEmpty else { return }
        if let latest = entries.last {
            lastEvent = latest
            if shouldBlink {
                switch latest.delivery {
                case .forwarded:
                    activeLEDState = .forwarded
                case .pluckControl, .pluckAndHelix, .learned:
                    activeLEDState = .pluckAction
                case .engineStopped, .noPluginMIDI:
                    activeLEDState = .engineStopped
                case .muted, .pluckConsumedRelease:
                    break
                }
            }
        }
        // Newest-first keeps live updates pinned to the top of the Monitor list.
        var updated = Array(entries.reversed())
        updated.append(contentsOf: recentEvents)
        if updated.count > Self.maxHistoryCount {
            updated.removeLast(updated.count - Self.maxHistoryCount)
        }
        recentEvents = updated
    }

    func fadeLED() {
        if activeLEDState != .idle {
            activeLEDState = .idle
        }
    }

    public func clear() {
        lastEvent = nil
        recentEvents = []
        activeLEDState = .idle
    }

    private static func formatLogLine(_ entry: MIDIMonitorEntry) -> String {
        let hintSuffix = entry.message.helixHint.map { " (\($0))" } ?? ""
        return "[\(entry.formattedTimestamp)] [\(entry.sourceName)] \(entry.message.shortDescription)\(hintSuffix) — \(entry.deliveryBadgeLabel)"
    }

    public func formatLogForCopy() -> String {
        guard !recentEvents.isEmpty else { return "No MIDI events captured." }
        return recentEvents.reversed().map(Self.formatLogLine).joined(separator: "\n")
    }

    /// Formats the rolling log with metadata header for saving as a plain-text `.txt` file.
    public func formatLogForExport(selectionName: String, exportDate: Date = Date()) -> String {
        let iso = Self.exportDateFormatter.string(from: exportDate)
        let header = [
            "Pluck MIDI Log Export",
            "Exported: \(iso)",
            "Input: \(selectionName)",
            "Events: \(recentEvents.count)",
            "---"
        ]
        guard !recentEvents.isEmpty else {
            return (header + ["No MIDI events captured."]).joined(separator: "\n") + "\n"
        }
        let body = recentEvents.reversed().map(Self.formatLogLine)
        return (header + body).joined(separator: "\n") + "\n"
    }

    private static let exportDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func defaultExportFilename(for date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return "pluck-midi-log-\(formatter.string(from: date)).txt"
    }
}

/// Cancels a `DispatchSourceUserDataOr` automatically on deallocation without MainActor isolation issues.
private final class WakeSourceToken: @unchecked Sendable {
    let source: DispatchSourceUserDataOr

    init(source: DispatchSourceUserDataOr) {
        self.source = source
    }

    func signal() {
        source.or(data: 1)
    }

    deinit {
        source.cancel()
    }
}

/// Manages CoreMIDI source discovery, virtual `"Pluck"` destination, hot-plug reconnection,
/// AU MIDI forwarding, Bluetooth MIDI pairing, and coalesced Monitor UI updates.
@MainActor
public final class MIDIManager: ObservableObject {
    public static let virtualPortName = "Pluck"

    public let activityModel = MIDIActivityModel()

    @Published public private(set) var availableSources: [MIDISource] = []
    @Published public private(set) var virtualPortReady: Bool = false
    @Published public private(set) var clientReady: Bool = false
    /// Live forwarding state for the Monitor badge; updated on routing and engine changes.
    @Published public private(set) var forwardingState: MIDIForwardingState = .engineStopped
    /// Persistent MIDI Learn mappings controlling Pluck itself.
    @Published public private(set) var controlMappings: [PluckMIDIAction: MIDIControlBinding] = [:]
    /// Action currently waiting for a pedal press in MIDI Learn mode, if any.
    @Published public private(set) var learningAction: PluckMIDIAction? = nil
    /// Buttons and pedals the user mapped, each with its targets.
    @Published private(set) var routes: [MIDIRoute] = []
    @Published private(set) var isLearningRoute = false
    /// What the loaded plugins offer to map.
    @Published private(set) var pluginParameters: [PluginParameter] = []
    /// Transient notice shown when MIDI Learn reassigns a binding from another Pluck action.
    @Published public var learnReassignedNotice: String? = nil

    @Published public var selection: MIDISelection = .allDevices {
        didSet {
            guard isInitialized, !isSuppressingDidSet else { return }
            persistSelection(selection)
            applyRouting()
        }
    }

    /// Invoked on the main actor when an incoming MIDI message triggers a mapped Pluck action.
    public var onPluckAction: (@MainActor (PluckMIDIAction, MIDITriggerIntent) -> Void)? = nil

    /// Receives the time of each mapped tap.
    var onTapTempo: (@MainActor (TimeInterval) -> Void)? = nil

    /// Returns the saved specific device if it is not currently connected, so the picker
    /// can display `<Name> (Disconnected)` without losing the user's preference.
    public var disconnectedSelectedDevice: (uniqueID: MIDIUniqueID, name: String)? {
        guard case .device(let uid, let name) = selection else { return nil }
        if findMatchingSource(uniqueID: uid, name: name, in: availableSources) == nil {
            return (uid, name)
        }
        return nil
    }

    /// Injectable presenter for the Bluetooth MIDI window (used in unit tests to avoid CoreBluetooth).
    var bluetoothWindowPresenter: (@MainActor () -> Void)? = nil
    /// Injectable plain-text exporter `(contents, suggestedFilename) -> didSave` (used in unit tests).
    var logExporter: (@MainActor (String, String) -> Bool)? = nil

    private enum Keys {
        static let selectionMode = "pluck.midiSelectionMode"
        static let selectedSourceUniqueID = "pluck.midiSelectedSourceUniqueID"
        static let selectedSourceName = "pluck.midiSelectedSourceName"
        static let controlMappings = "pluck.midiControlMappings"
        static let routes = "pluck.midiLatches"
    }

    private let hardware: MIDIHardwareProviding
    private let userDefaults: UserDefaults
    private let sink = MIDISink()
    private let ringBuffer = MIDIEventsRingBuffer(capacity: 64)
    private let logger = Logger(subsystem: "pl.tepper.Pluck", category: "MIDI")

    private var wakeToken: WakeSourceToken?
    private var bluetoothWindowController: CABTLEMIDIWindowController?
    private var isInitialized = false
    private var isActivated = false
    private var isSuppressingDidSet = false
    private var nextEntryID: UInt64 = 1
    private var activeLearnGeneration: UInt64 = 0
    private var drainScratch: [MIDIRawEvent] = []
    private var parameterTrees: [HostedPlugin: AUParameterTree] = [:]
    private var testPositions: [UUID: Double] = [:]
    private var lastDrainUptime: TimeInterval = 0
    private var throttleWorkItem: DispatchWorkItem?
    private var ledFadeWorkItem: DispatchWorkItem?
    private var setupDebounceWorkItem: DispatchWorkItem?

    public convenience init() {
        self.init(hardware: SystemMIDIHardware(), userDefaults: .standard)
    }

    init(hardware: MIDIHardwareProviding, userDefaults: UserDefaults = .standard) {
        self.hardware = hardware
        self.userDefaults = userDefaults
        self.selection = Self.loadPersistedSelection(from: userDefaults)
        self.controlMappings = Self.loadPersistedMappings(from: userDefaults)
        self.routes = userDefaults.data(forKey: Keys.routes)
            .flatMap { try? JSONDecoder().decode([MIDIRoute].self, from: $0) } ?? []
        self.isInitialized = true
        sink.setControlMappings(controlMappings)
        sink.setRoutes(routes)
        applySinkRouting()
    }

    // MARK: - Lifecycle

    /// Starts CoreMIDI monitoring, creates the `"Pluck"` virtual port, and connects matching sources.
    public func activate() {
        guard !isActivated else { return }
        isActivated = true

        let wakeSource = DispatchSource.makeUserDataOrSource(queue: .main)
        wakeSource.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleWakeupOnMain()
            }
        }
        wakeSource.resume()
        let token = WakeSourceToken(source: wakeSource)
        self.wakeToken = token

        let sinkRef = self.sink
        let bufferRef = self.ringBuffer

        let result = hardware.start(
            virtualPortName: Self.virtualPortName,
            onSetupChanged: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleSetupRefresh()
                }
            },
            onHardwareMessage: { endpointRef, uniqueID, message in
                let decision = sinkRef.process(message, origin: .hardware)
                let raw = MIDIRawEvent(
                    timestamp: CFAbsoluteTimeGetCurrent(),
                    origin: .hardware,
                    endpointRef: endpointRef,
                    sourceUniqueID: uniqueID,
                    message: decision.converted ?? message,
                    delivery: decision.delivery,
                    matchedActionTag: decision.matchedActionTag,
                    triggerIntent: decision.triggerIntent,
                    isLearnCapture: decision.isLearnCapture
                )
                bufferRef.append(raw)
                token.signal()
            },
            onVirtualMessage: { message in
                let decision = sinkRef.process(message, origin: .virtualPort)
                let raw = MIDIRawEvent(
                    timestamp: CFAbsoluteTimeGetCurrent(),
                    origin: .virtualPort,
                    endpointRef: 0,
                    sourceUniqueID: 0,
                    message: decision.converted ?? message,
                    delivery: decision.delivery,
                    matchedActionTag: decision.matchedActionTag,
                    triggerIntent: decision.triggerIntent,
                    isLearnCapture: decision.isLearnCapture
                )
                bufferRef.append(raw)
                token.signal()
            }
        )

        self.clientReady = result.clientReady
        self.virtualPortReady = result.virtualPortReady

        refreshSources()
    }

    /// Tears down CoreMIDI ports and virtual destination cleanly on app termination.
    public func stop() {
        setupDebounceWorkItem?.cancel()
        setupDebounceWorkItem = nil
        throttleWorkItem?.cancel()
        throttleWorkItem = nil
        ledFadeWorkItem?.cancel()
        ledFadeWorkItem = nil
        wakeToken = nil
        cancelLearn()
        sink.clearEngineActive()
        hardware.stop()
        isActivated = false
        clientReady = false
        virtualPortReady = false
        syncForwardingState()
    }

    private func syncForwardingState() {
        let state = sink.forwardingState()
        if forwardingState != state {
            forwardingState = state
        }
    }

    // MARK: - Audio Engine Bridge (nonisolated for audioQueue)

    /// Installs the active Audio Unit's MIDI schedule block once the audio engine has started.
    nonisolated func attachAudioUnitSink(
        _ scheduleBlock: AUScheduleMIDIEventBlock?,
        auxScheduleBlock: AUScheduleMIDIEventBlock? = nil
    ) {
        sink.setEngineActive(scheduleBlock: scheduleBlock, auxScheduleBlock: auxScheduleBlock)
        Task { @MainActor [weak self] in self?.syncForwardingState() }
    }

    /// Clears the Audio Unit MIDI schedule block before tearing down the audio engine.
    nonisolated func detachAudioUnitSink() {
        sink.clearEngineActive()
        Task { @MainActor [weak self] in self?.syncForwardingState() }
    }

    func setAuxChannel(_ channel: Int?) {
        sink.setAuxChannel(channel)
    }

    /// `handler` runs on CoreMIDI's thread with each value (`0...127`) mapped to Aux Send Level.
    func setAuxLevelHandler(_ handler: @escaping @Sendable (UInt8) -> Void) {
        sink.setAuxLevelHandler(handler)
    }

    // MARK: - Pluck Control & MIDI Learn

    /// Arms MIDI Learn for `action`. The next valid CC (`0...127`), Note On (vel>0), or PC message
    /// will be captured and bound without forwarding it to Helix.
    public func beginLearn(for action: PluckMIDIAction) {
        learnReassignedNotice = nil
        activeLearnGeneration &+= 1
        isLearningRoute = false
        learningAction = action
        sink.beginLearn(for: action, generation: activeLearnGeneration)
    }

    /// Cancels any active MIDI Learn session and resumes normal routing.
    public func cancelLearn() {
        activeLearnGeneration &+= 1
        sink.cancelLearn()
        learningAction = nil
        isLearningRoute = false
    }

    // MARK: - Mapping

    /// Waits for a button or pedal to map.
    func beginRouteLearn() {
        cancelLearn()
        learnReassignedNotice = nil
        isLearningRoute = true
        sink.beginRouteLearn()
    }

    /// A button does one thing, so it is taken from the route or Pluck action that had it.
    func addRoute(_ route: MIDIRoute) {
        if let action = PluckMIDIAction.allCases.first(where: {
            controlMappings[$0]?.sameMessageSource(as: route.source) == true
        }) {
            setBinding(nil, for: action)
            learnReassignedNotice = "Ese botón controlaba \(action.displayName) en Pluck. Ahora va a Helix."
        }
        setRoutes(routes.filter { !$0.source.sameMessageSource(as: route.source) } + [route])
    }

    func removeRoute(_ id: UUID) {
        setRoutes(routes.filter { $0.id != id })
    }

    func setRouteMode(_ mode: MIDIRouteMode, for id: UUID) {
        updateRoute(id) { $0.mode = mode }
    }

    func addTarget(to id: UUID) {
        let controller = freeController()
        updateRoute(id) { $0.targets.append(MIDIRouteTarget(destination: .controlChange(controller))) }
    }

    func updateTarget(_ target: MIDIRouteTarget, in id: UUID) {
        updateRoute(id) { route in
            guard let index = route.targets.firstIndex(where: { $0.id == target.id }) else { return }
            route.targets[index] = target
        }
    }

    func removeTarget(_ targetID: UUID, from id: UUID) {
        updateRoute(id) { route in route.targets.removeAll { $0.id == targetID } }
    }

    /// Sends one target alone, one end and then the other on each click, so Helix can learn a
    /// single CC of a button that sends several.
    @discardableResult
    func sendTarget(_ target: MIDIRouteTarget, of route: MIDIRoute) -> Bool {
        let position = testPositions[target.id] == 1 ? 0.0 : 1.0
        guard sink.send(target, channel: route.source.channel, position: position) else { return false }
        testPositions[target.id] = position
        return true
    }

    private func updateRoute(_ id: UUID, _ change: (inout MIDIRoute) -> Void) {
        guard let index = routes.firstIndex(where: { $0.id == id }) else { return }
        var changed = routes
        change(&changed[index])
        setRoutes(changed)
    }

    /// A CC that nothing here uses, from those MIDI leaves undefined where possible.
    private func freeController() -> UInt8 {
        var used = Set(routes.flatMap { route in
            route.targets.compactMap { target -> UInt8? in
                if case .controlChange(let controller) = target.destination { return controller }
                return nil
            }
        })
        used.formUnion(routes.filter { $0.source.kind == .controlChange }.map(\.source.number))
        used.formUnion(controlMappings.values.filter { $0.kind == .controlChange }.map(\.number))
        let candidates: [UInt8] = Array(20...31) + Array(85...90) + Array(107...119) + Array(14...19)
        return candidates.first { !used.contains($0) } ?? 20
    }

    /// `tree` belongs to the plugin now loaded, or is `nil` when there is none.
    func setParameterTree(_ tree: AUParameterTree?, for plugin: HostedPlugin) {
        parameterTrees[plugin] = tree
        refreshParameters()
    }

    /// Reads the parameters again; Helix may rename them as its assignments change.
    func refreshParameters() {
        var handles: [String: ParameterHandle] = [:]
        var found: [PluginParameter] = []
        for plugin in HostedPlugin.allCases {
            for parameter in parameterTrees[plugin]?.allParameters ?? [] where parameter.flags.contains(.flag_IsWritable) {
                let entry = PluginParameter(plugin: plugin, address: parameter.address, name: parameter.displayName)
                handles[entry.id] = ParameterHandle(parameter: parameter)
                found.append(entry)
            }
        }
        sink.setParameters(handles)
        if found != pluginParameters { pluginParameters = found }
    }

    private func setRoutes(_ newRoutes: [MIDIRoute]) {
        routes = newRoutes
        sink.setRoutes(newRoutes)
        if let data = try? JSONEncoder().encode(newRoutes) {
            userDefaults.set(data, forKey: Keys.routes)
        }
    }

    /// Sets or removes a binding for `action`. If another action already uses the same
    /// `(channel, kind, number)`, that older binding is cleared and returned via `learnReassignedNotice`.
    public func setBinding(_ binding: MIDIControlBinding?, for action: PluckMIDIAction) {
        var movedFrom: PluckMIDIAction? = nil
        if let binding {
            for other in PluckMIDIAction.allCases where other != action {
                if let existing = controlMappings[other], existing.sameMessageSource(as: binding) {
                    movedFrom = other
                    controlMappings[other] = nil
                }
            }
            controlMappings[action] = binding
            if routes.contains(where: { $0.source.sameMessageSource(as: binding) }) {
                setRoutes(routes.filter { !$0.source.sameMessageSource(as: binding) })
            }
            learnReassignedNotice = movedFrom.map { "Moved \(binding.displayLabel) from \($0.displayName)." }
        } else {
            controlMappings[action] = nil
        }

        persistMappings(controlMappings)
        sink.setControlMappings(controlMappings)
    }

    public func setTriggerMode(_ mode: MIDITriggerMode, for action: PluckMIDIAction) {
        guard var binding = controlMappings[action] else { return }
        binding.triggerMode = mode
        controlMappings[action] = binding
        persistMappings(controlMappings)
        sink.setControlMappings(controlMappings)
    }

    public func setPassThrough(_ enabled: Bool, for action: PluckMIDIAction) {
        guard var binding = controlMappings[action] else { return }
        binding.passThroughToHelix = enabled
        controlMappings[action] = binding
        persistMappings(controlMappings)
        sink.setControlMappings(controlMappings)
    }

    public func resetMappingsToDefaults() {
        controlMappings = MIDIControlBinding.defaultMappings
        learnReassignedNotice = nil
        cancelLearn()
        persistMappings(controlMappings)
        sink.setControlMappings(controlMappings)
    }

    public func clearAllMappings() {
        controlMappings = [:]
        learnReassignedNotice = nil
        cancelLearn()
        persistMappings(controlMappings)
        sink.setControlMappings(controlMappings)
    }

    // MARK: - Debugging & Setup Actions

    /// Exports the rolling MIDI Monitor log as a plain-text `.txt` file using `NSSavePanel`
    /// (or the injected `logExporter` in unit tests).
    public func exportLogToTextFile(completion: (@MainActor (Bool) -> Void)? = nil) {
        guard !activityModel.recentEvents.isEmpty else {
            completion?(false)
            return
        }
        let content = activityModel.formatLogForExport(selectionName: selection.displayName)
        let filename = MIDIActivityModel.defaultExportFilename()

        if let exporter = logExporter {
            let ok = exporter(content, filename)
            completion?(ok)
            return
        }

        let panel = NSSavePanel()
        panel.title = "Export MIDI Log"
        panel.nameFieldStringValue = filename
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true

        let result = panel.runModal()
        guard result == .OK, let url = panel.url else {
            completion?(false)
            return
        }

        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            completion?(true)
        } catch {
            logger.error("Failed to export MIDI log: \(error.localizedDescription, privacy: .public)")
            completion?(false)
        }
    }

    /// Returns the mapped Pluck action whose binding matches `message`, if any.
    public func matchedPluckControl(for message: MIDIMessage) -> (action: PluckMIDIAction, binding: MIDIControlBinding)? {
        for action in PluckMIDIAction.allCases {
            if let binding = controlMappings[action], binding.matches(message) {
                return (action, binding)
            }
        }
        return nil
    }

    /// Sends a test MIDI message through Pluck Control matching and into the loaded Audio Unit,
    /// recording it in the Monitor log (active Learn is still reserved for real inputs).
    @discardableResult
    public func sendTestMessage(_ message: MIDIMessage) -> MIDIDeliveryStatus {
        let decision = sink.process(message, origin: .testSender)
        let raw = MIDIRawEvent(
            timestamp: CFAbsoluteTimeGetCurrent(),
            origin: .testSender,
            endpointRef: 0,
            sourceUniqueID: 0,
            message: decision.converted ?? message,
            delivery: decision.delivery,
            matchedActionTag: decision.matchedActionTag,
            triggerIntent: decision.triggerIntent,
            isLearnCapture: decision.isLearnCapture
        )
        ringBuffer.append(raw)
        drainEventsOnMain()
        return decision.delivery
    }

    /// Sends Helix Next Snapshot (`CC 69 = 8`) on the specified channel (1...16).
    @discardableResult
    public func sendNextSnapshotTest(channel: Int = 1) -> MIDIDeliveryStatus {
        sendTestMessage(.controlChange(channel: channel, controller: 69, value: 8))
    }

    /// Sends Helix Previous Snapshot (`CC 69 = 9`) on the specified channel (1...16).
    @discardableResult
    public func sendPrevSnapshotTest(channel: Int = 1) -> MIDIDeliveryStatus {
        sendTestMessage(.controlChange(channel: channel, controller: 69, value: 9))
    }

    /// Opens Apple's built-in macOS Bluetooth LE MIDI pairing window.
    public func showBluetoothMIDIWindow() {
        if let presenter = bluetoothWindowPresenter {
            presenter()
            return
        }
        if bluetoothWindowController == nil {
            bluetoothWindowController = CABTLEMIDIWindowController()
        }
        bluetoothWindowController?.showWindow(nil)
        bluetoothWindowController?.window?.makeKeyAndOrderFront(nil)
    }

    /// Opens macOS Audio MIDI Setup as a fallback for IAC Driver or advanced MIDI studio routing.
    public func openAudioMIDISetup() {
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Audio MIDI Setup.app")
        NSWorkspace.shared.open(url)
    }

    /// Formats a MIDI status summary for `Help → Copy Audio Diagnostics`.
    public func buildDiagnosticsSection() -> String {
        let counts = ringBuffer.snapshotCounts()
        let sourceList: String
        if availableSources.isEmpty {
            sourceList = "None"
        } else {
            sourceList = availableSources.map { "\($0.name) [uid=\($0.uniqueID)]" }.joined(separator: ", ")
        }
        let mappingSummaryParts = PluckMIDIAction.allCases.compactMap { action -> String? in
            guard let binding = controlMappings[action] else { return nil }
            let mode = binding.kind == .programChange ? "toggle" : binding.triggerMode.label(for: binding.kind).lowercased()
            let pass = binding.passThroughToHelix ? ", +Helix" : ""
            return "\(action.shortLogLabel)=\(binding.displayLabel) (\(mode)\(pass))"
        }
        let mappingSummary = mappingSummaryParts.isEmpty ? "None" : mappingSummaryParts.joined(separator: ", ")
        let lastSummary = activityModel.lastEvent.map {
            "[\($0.sourceName)] \($0.message.shortDescription) (\($0.deliveryBadgeLabel))"
        } ?? "None"

        return """
        - MIDI Selection: \(selection.displayName)\(disconnectedSelectedDevice != nil ? " (Disconnected)" : "")
        - MIDI Forwarding: \(sink.forwardingState().diagnosticsLabel)
        - MIDI Virtual Port ('\(Self.virtualPortName)'): \(virtualPortReady ? "Active" : "Unavailable")
        - MIDI Sources (\(availableSources.count)): \(sourceList)
        - MIDI Pluck Control: \(mappingSummary)
        - MIDI Mapping: \(routes.isEmpty ? "None" : routes.map(Self.summary).joined(separator: "; "))
        - Mappable Parameters: \(HostedPlugin.allCases.map { plugin in "\(plugin.rawValue)=\(pluginParameters.filter { $0.plugin == plugin }.count)" }.joined(separator: ", "))
        - MIDI Counts: received=\(counts.received), forwarded=\(counts.forwarded), pluckActions=\(counts.pluckActions), stopped=\(counts.droppedStopped), muted=\(counts.droppedMuted), noSink=\(counts.droppedNoSink)
        - Last MIDI Event: \(lastSummary)
        """
    }

    private static func summary(_ route: MIDIRoute) -> String {
        let targets = route.targets.map { target -> String in
            let name: String
            switch target.destination {
            case .controlChange(let controller): name = "CC \(controller)"
            case .parameter(let plugin, _, let parameter): name = "\(plugin.rawValue) \(parameter)"
            }
            let range = "\(Int(target.minimum * 100))-\(Int(target.maximum * 100))%"
            return "\(name) \(range)\(target.isInverted ? " inverted" : "")"
        }
        return "\(route.source.displayLabel) (\(route.mode.rawValue)) -> \(targets.joined(separator: " + "))"
    }

    // MARK: - Discovery & Routing

    /// Re-enumerates connected CoreMIDI sources and updates port connections without touching audio.
    public func refreshSources() {
        let fresh = hardware.listSources()
        availableSources = fresh

        // Keep saved device selection synced when matched by displayName (e.g., cheap uniqueID == 0 cables).
        if case .device(let savedUID, let savedName) = selection,
           let matched = findMatchingSource(uniqueID: savedUID, name: savedName, in: fresh),
           (matched.uniqueID != savedUID || matched.name != savedName) {
            isSuppressingDidSet = true
            selection = .device(uniqueID: matched.uniqueID, name: matched.name)
            persistSelection(selection)
            isSuppressingDidSet = false
        }

        applyRouting()
    }

    private func scheduleSetupRefresh() {
        setupDebounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshSources()
            }
        }
        setupDebounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50), execute: item)
    }

    private func applyRouting() {
        applySinkRouting()
        switch selection {
        case .allDevices:
            hardware.connect(sources: availableSources)
        case .virtualPort, .off:
            hardware.connect(sources: [])
        case .device(let uid, let name):
            let match = findMatchingSource(uniqueID: uid, name: name, in: availableSources)
            hardware.connect(sources: match.map { [$0] } ?? [])
        }
        if selection == .off {
            cancelLearn()
            activityModel.fadeLED()
        }
    }

    /// Updates which origins the sink accepts for the current selection and republishes the badge state.
    private func applySinkRouting() {
        switch selection {
        case .allDevices:
            sink.setRouting(acceptHardware: true, acceptVirtual: true)
        case .virtualPort:
            sink.setRouting(acceptHardware: false, acceptVirtual: true)
        case .device:
            sink.setRouting(acceptHardware: true, acceptVirtual: false)
        case .off:
            sink.setRouting(acceptHardware: false, acceptVirtual: false)
        }
        syncForwardingState()
    }

    /// Matches a saved device by non-zero `uniqueID` first, falling back to exact display name.
    private func findMatchingSource(uniqueID: MIDIUniqueID, name: String, in sources: [MIDISource]) -> MIDISource? {
        if uniqueID != 0, let byUID = sources.first(where: { $0.uniqueID == uniqueID }) {
            return byUID
        }
        return sources.first(where: { $0.name == name })
    }

    // MARK: - Coalesced UI Drain (0 Hz idle, ≤ 20 Hz during bursts)

    private func handleWakeupOnMain() {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastDrainUptime
        let minInterval: TimeInterval = 0.05 // 20 Hz ceiling
        let isUrgent = ringBuffer.takeHasUrgentEvent() || sink.hasPendingLearnCapture()

        if isUrgent || elapsed >= minInterval {
            throttleWorkItem?.cancel()
            throttleWorkItem = nil
            drainEventsOnMain()
        } else if throttleWorkItem == nil {
            let delay = max(0.005, minInterval - elapsed)
            let item = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.throttleWorkItem = nil
                    self.drainEventsOnMain()
                }
            }
            throttleWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func drainEventsOnMain() {
        lastDrainUptime = ProcessInfo.processInfo.systemUptime
        if let capture = sink.takePendingLearnCapture(),
           capture.generation == activeLearnGeneration,
           learningAction == capture.action {
            completeLearnCapture(capture.binding, for: capture.action)
        }

        if let route = sink.takePendingRoute(), isLearningRoute {
            isLearningRoute = false
            addRoute(route)
        }

        ringBuffer.drain(into: &drainScratch)
        guard !drainScratch.isEmpty else { return }

        var entries: [MIDIMonitorEntry] = []
        entries.reserveCapacity(drainScratch.count)
        var pendingActions: [(PluckMIDIAction, MIDITriggerIntent)] = []

        for raw in drainScratch {
            let matchedAction = PluckMIDIAction(rawTag: raw.matchedActionTag)

            if raw.triggerIntent != .none, let action = matchedAction {
                if action == .tapTempo {
                    // With the time it arrived, which is steadier than when this runs.
                    onTapTempo?(raw.timestamp)
                } else {
                    pendingActions.append((action, raw.triggerIntent))
                }
            }

            let sourceName = resolveSourceName(for: raw)
            let entry = MIDIMonitorEntry(
                id: nextEntryID,
                timestamp: Date(timeIntervalSinceReferenceDate: raw.timestamp),
                sourceName: sourceName,
                message: raw.message,
                delivery: raw.delivery,
                matchedAction: matchedAction
            )
            nextEntryID &+= 1
            entries.append(entry)
        }

        let shouldBlink = selection != .off
        activityModel.record(entries: entries, shouldBlink: shouldBlink)

        if shouldBlink && entries.contains(where: { $0.delivery != .muted && $0.delivery != .pluckConsumedRelease }) {
            ledFadeWorkItem?.cancel()
            let fade = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    self?.activityModel.fadeLED()
                }
            }
            ledFadeWorkItem = fade
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150), execute: fade)
        }

        if pendingActions.contains(where: { $0.0.isContinuous }) {
            pendingActions.removeAll { $0.0.isContinuous }
            onPluckAction?(.auxSendLevel, .setOn)
        }
        for (action, intent) in pendingActions {
            logger.info("MIDI Pluck action triggered: \(action.displayName, privacy: .public) (intent=\(intent.rawValue))")
            onPluckAction?(action, intent)
        }
    }

    private func completeLearnCapture(_ binding: MIDIControlBinding, for action: PluckMIDIAction) {
        setBinding(binding, for: action)
        learningAction = nil
    }

    private func resolveSourceName(for raw: MIDIRawEvent) -> String {
        switch raw.origin {
        case .virtualPort:
            return "\(Self.virtualPortName) (Virtual)"
        case .testSender:
            return "Test MIDI"
        case .hardware:
            if raw.endpointRef != 0,
               let byEndpoint = availableSources.first(where: { $0.endpointRef == raw.endpointRef }) {
                return byEndpoint.name
            }
            if raw.sourceUniqueID != 0,
               let byUID = availableSources.first(where: { $0.uniqueID == raw.sourceUniqueID }) {
                return byUID.name
            }
            return "MIDI Device"
        }
    }

    // MARK: - Persistence

    private func persistSelection(_ sel: MIDISelection) {
        switch sel {
        case .allDevices:
            userDefaults.set("all", forKey: Keys.selectionMode)
        case .virtualPort:
            userDefaults.set("virtual", forKey: Keys.selectionMode)
        case .device(let uid, let name):
            userDefaults.set("device", forKey: Keys.selectionMode)
            userDefaults.set(Int(uid), forKey: Keys.selectedSourceUniqueID)
            userDefaults.set(name, forKey: Keys.selectedSourceName)
        case .off:
            userDefaults.set("off", forKey: Keys.selectionMode)
        }
    }

    private static func loadPersistedSelection(from defaults: UserDefaults) -> MIDISelection {
        guard let mode = defaults.string(forKey: Keys.selectionMode) else {
            return .allDevices
        }
        switch mode {
        case "all":
            return .allDevices
        case "virtual":
            return .virtualPort
        case "off":
            return .off
        case "device":
            let uid = MIDIUniqueID(defaults.object(forKey: Keys.selectedSourceUniqueID) as? Int ?? 0)
            let name = defaults.string(forKey: Keys.selectedSourceName) ?? ""
            guard !name.isEmpty else { return .allDevices }
            return .device(uniqueID: uid, name: name)
        default:
            return .allDevices
        }
    }

    private func persistMappings(_ mappings: [PluckMIDIAction: MIDIControlBinding]) {
        var encoded: [String: MIDIControlBinding] = [:]
        for (action, binding) in mappings {
            encoded[action.rawValue] = binding
        }
        if let data = try? JSONEncoder().encode(encoded) {
            userDefaults.set(data, forKey: Keys.controlMappings)
        }
    }

    private static func loadPersistedMappings(from defaults: UserDefaults) -> [PluckMIDIAction: MIDIControlBinding] {
        guard let data = defaults.data(forKey: Keys.controlMappings),
              let decoded = try? JSONDecoder().decode([String: MIDIControlBinding].self, from: data) else {
            return MIDIControlBinding.defaultMappings
        }
        var result: [PluckMIDIAction: MIDIControlBinding] = [:]
        for action in PluckMIDIAction.allCases {
            guard let binding = decoded[action.rawValue] else { continue }
            let isDuplicate = result.values.contains { $0.sameMessageSource(as: binding) }
            if !isDuplicate {
                result[action] = binding
            }
        }
        return result
    }
}
