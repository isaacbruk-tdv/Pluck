import Foundation
import AVFoundation
import AudioToolbox
import os

/// Identity of an Audio Unit effect that can be loaded into the aux send.
public struct AuxPlugin: Codable, Hashable, Identifiable, Sendable {
    public let type: UInt32
    public let subType: UInt32
    public let manufacturer: UInt32
    public let name: String
    public let vendor: String

    public var id: String { "\(type)-\(subType)-\(manufacturer)" }

    public var componentDescription: AudioComponentDescription {
        AudioComponentDescription(
            componentType: type,
            componentSubType: subType,
            componentManufacturer: manufacturer,
            componentFlags: 0,
            componentFlagsMask: 0
        )
    }

    /// Stable filename for this plugin's saved state.
    var stateFilename: String { "aux-\(id).plist" }

    /// Helix Native and Helix Stadium Native can't share a process (see docs/plugin-loading.md),
    /// and Pluck's own internal gain units are not user plugins.
    static func isAllowed(_ desc: AudioComponentDescription) -> Bool {
        let isHelix = SupportedPlugin.allCases.contains {
            $0.componentDescription.componentSubType == desc.componentSubType &&
                $0.componentDescription.componentManufacturer == desc.componentManufacturer
        }
        let isPluckInternal = desc.componentManufacturer == RampedGainAudioUnit.componentDescription.componentManufacturer
        return !isHelix && !isPluckInternal
    }

    /// Installed effect Audio Units, sorted by vendor and then name.
    static func scanInstalled() -> [AuxPlugin] {
        let manager = AVAudioUnitComponentManager.shared()
        var seen = Set<String>()
        var result: [AuxPlugin] = []
        for type in [kAudioUnitType_Effect, kAudioUnitType_MusicEffect] {
            let query = AudioComponentDescription(
                componentType: type,
                componentSubType: 0,
                componentManufacturer: 0,
                componentFlags: 0,
                componentFlagsMask: 0
            )
            for component in manager.components(matching: query) {
                let desc = component.audioComponentDescription
                guard isAllowed(desc) else { continue }
                let plugin = AuxPlugin(
                    type: desc.componentType,
                    subType: desc.componentSubType,
                    manufacturer: desc.componentManufacturer,
                    name: component.name,
                    vendor: component.manufacturerName
                )
                if seen.insert(plugin.id).inserted {
                    result.append(plugin)
                }
            }
        }
        return result.sorted {
            let vendorOrder = $0.vendor.localizedCaseInsensitiveCompare($1.vendor)
            if vendorOrder != .orderedSame { return vendorOrder == .orderedAscending }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}

/// How the aux plugin sits in the signal. All three use the same audio graph and differ only in
/// levels, so switching while playing is a 5 ms crossfade, not a restart.
public enum AuxMode: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Helix -> plugin -> mix. The plugin's own Mix control sets dry and wet.
    case series
    /// Helix -> mix, plus the full signal -> plugin -> mix.
    case parallel
    /// Helix -> mix, plus an adjustable send -> plugin -> mix.
    case send

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .series: return "Series"
        case .parallel: return "Parallel"
        case .send: return "Send"
        }
    }

    public var helpText: String {
        switch self {
        case .series: return "All of Helix goes through the plugin. Set dry and wet with the plugin's own Mix."
        case .parallel: return "Helix goes to the mix, and the plugin gets the full signal alongside. Set the plugin to 100% wet."
        case .send: return "Helix goes to the mix, and Send sets how much feeds the plugin. Set the plugin to 100% wet."
        }
    }
}

/// Thread-safe levels for the aux send, shared by the UI, the audio queue and CoreMIDI callbacks.
/// A MIDI pedal writes straight to the gain unit's atomic target, so sweeps don't wait for the UI.
final class AuxSendControl: @unchecked Sendable {
    private let lock = UnfairLock()
    private var sendDB: Float
    private var returnDB: Float
    private var mode: AuxMode
    private var isMuted = false
    private var dryUnit: RampedGainAudioUnit?
    private var sendUnit: RampedGainAudioUnit?
    private var returnUnit: RampedGainAudioUnit?

    init(sendDB: Float, returnDB: Float, mode: AuxMode = .send) {
        self.mode = mode
        self.sendDB = OutputGain.clamp(sendDB)
        self.returnDB = OutputGain.clamp(returnDB)
    }

    var currentSendDB: Float { lock.withLock { sendDB } }

    /// Levels of the three paths with mode and mute applied. Muting in series brings the dry
    /// path back, so it takes the plugin out without silencing the guitar.
    var effectiveLevels: (dry: Float, send: Float, return: Float) {
        lock.withLock { levelsLocked() }
    }

    func setMode(_ newMode: AuxMode) {
        lock.withLock {
            mode = newMode
            applyLocked()
        }
    }

    func setSendDB(_ db: Float) {
        lock.withLock {
            sendDB = OutputGain.clamp(db)
            applyLocked()
        }
    }

    func setReturnDB(_ db: Float) {
        lock.withLock {
            returnDB = OutputGain.clamp(db)
            applyLocked()
        }
    }

    /// Mutes the send, not the return, so reverb and delay tails ring out.
    func setMuted(_ muted: Bool) {
        lock.withLock {
            isMuted = muted
            applyLocked()
        }
    }

    func attach(dryUnit: RampedGainAudioUnit, sendUnit: RampedGainAudioUnit, returnUnit: RampedGainAudioUnit) {
        lock.withLock {
            self.dryUnit = dryUnit
            self.sendUnit = sendUnit
            self.returnUnit = returnUnit
            applyLocked()
        }
    }

    func detach() {
        lock.withLock {
            dryUnit = nil
            sendUnit = nil
            returnUnit = nil
        }
    }

    /// Heel down (`0`) is silent; toe down (`127`) is unity, so a pedal never boosts the send.
    static func sendDB(forMIDIValue value: UInt8) -> Float {
        let position = Double(min(value, 127)) / 127.0 * OutputGain.unitySliderPosition
        return OutputGain.db(fromSliderPosition: position)
    }

    private func levelsLocked() -> (dry: Float, send: Float, return: Float) {
        let dry = mode == .series && !isMuted ? OutputGain.mutedDB : OutputGain.unityDB
        let feed = mode == .send ? sendDB : OutputGain.unityDB
        return (dry, isMuted ? OutputGain.mutedDB : feed, returnDB)
    }

    private func applyLocked() {
        let levels = levelsLocked()
        dryUnit?.setGainDB(levels.dry)
        sendUnit?.setGainDB(levels.send)
        returnUnit?.setGainDB(levels.return)
    }
}

/// Loading state of the aux plugin.
public enum AuxSendStatus: Equatable, Sendable {
    case empty
    case loading
    case ready
    case failed(String)
}

/// Carries an `AVAudioUnit` across the instantiation callback. Safe because the unit is only
/// handed over, never used from both sides; SDKs before macOS 27 don't declare it Sendable.
private struct AuxUnitBox: @unchecked Sendable {
    let unit: AVAudioUnit?
}

/// Owns the aux send: which plugin is loaded, its levels, its saved state and its MIDI channel.
@MainActor
public final class AuxSendModel: ObservableObject {
    @Published public private(set) var availablePlugins: [AuxPlugin] = []
    @Published public private(set) var selectedPlugin: AuxPlugin? = nil
    @Published public private(set) var status: AuxSendStatus = .empty
    @Published public private(set) var sendDB: Float
    @Published public private(set) var returnDB: Float
    @Published public private(set) var isMuted = false
    @Published public private(set) var mode: AuxMode
    /// MIDI channel (`1...16`) routed to the aux plugin instead of Helix, or `nil` for none.
    @Published public private(set) var midiChannel: Int? = nil

    public private(set) var unit: AVAudioUnit?

    let control: AuxSendControl
    var onUnitChanged: (@MainActor (AVAudioUnit?) -> Void)?
    var onMIDIChannelChanged: (@MainActor (Int?) -> Void)?

    public static let defaultSendDB: Float = -12.0

    private enum Keys {
        static let plugin = "pluck.aux.plugin"
        static let sendDB = "pluck.aux.sendDB"
        static let returnDB = "pluck.aux.returnDB"
        static let midiChannel = "pluck.aux.midiChannel"
        static let mode = "pluck.aux.mode"
        static let loadInProgress = "pluck.aux.loadInProgress"
    }

    private let userDefaults: UserDefaults
    private let stateDirectoryURL: URL?
    private let logger = Logger(subsystem: "pl.tepper.Pluck", category: "AuxSend")
    private var isActivated = false
    private var loadGeneration = 0

    init(userDefaults: UserDefaults, stateDirectoryURL: URL?) {
        self.userDefaults = userDefaults
        self.stateDirectoryURL = stateDirectoryURL

        func savedLevel(_ key: String, fallback: Float) -> Float {
            guard let raw = (userDefaults.object(forKey: key) as? NSNumber)?.doubleValue else { return fallback }
            return OutputGain.decodeFromStorage(raw)
        }
        let send = savedLevel(Keys.sendDB, fallback: Self.defaultSendDB)
        let ret = savedLevel(Keys.returnDB, fallback: OutputGain.unityDB)
        self.sendDB = send
        self.returnDB = ret
        let savedMode = userDefaults.string(forKey: Keys.mode).flatMap(AuxMode.init(rawValue:)) ?? .send
        self.mode = savedMode
        self.control = AuxSendControl(sendDB: send, returnDB: ret, mode: savedMode)

        if let channel = userDefaults.object(forKey: Keys.midiChannel) as? Int, (1...16).contains(channel) {
            self.midiChannel = channel
        }
        if let data = userDefaults.data(forKey: Keys.plugin) {
            self.selectedPlugin = try? JSONDecoder().decode(AuxPlugin.self, from: data)
        }
    }

    // MARK: - Loading

    /// Scans installed plugins and reloads the last one used. Called once the main window appears.
    public func activate() {
        guard !isActivated else { return }
        isActivated = true
        rescan()
        onMIDIChannelChanged?(midiChannel)
        guard let plugin = selectedPlugin else { return }

        // The marker is only still set if Pluck went down while loading this plugin. Don't load
        // it again by itself, or Pluck could crash on every launch.
        if userDefaults.bool(forKey: Keys.loadInProgress) {
            userDefaults.set(false, forKey: Keys.loadInProgress)
            status = .failed("\(plugin.name) didn't finish loading last time.")
            return
        }
        load(plugin)
    }

    public func rescan() {
        availablePlugins = AuxPlugin.scanInstalled()
    }

    public func select(_ plugin: AuxPlugin) {
        guard plugin != selectedPlugin || unit == nil else { return }
        unload()
        selectedPlugin = plugin
        if let data = try? JSONEncoder().encode(plugin) {
            userDefaults.set(data, forKey: Keys.plugin)
        }
        load(plugin)
    }

    public func retry() {
        guard let plugin = selectedPlugin, status != .loading, unit == nil else { return }
        load(plugin)
    }

    public func remove() {
        unload()
        selectedPlugin = nil
        userDefaults.removeObject(forKey: Keys.plugin)
        status = .empty
    }

    private func unload() {
        loadGeneration += 1
        saveState()
        userDefaults.set(false, forKey: Keys.loadInProgress)
        guard unit != nil else { return }
        unit = nil
        status = .empty
        onUnitChanged?(nil)
    }

    private func load(_ plugin: AuxPlugin) {
        loadGeneration += 1
        let generation = loadGeneration
        status = .loading
        userDefaults.set(true, forKey: Keys.loadInProgress)
        logger.info("Loading aux plugin \(plugin.name, privacy: .public)")

        Self.instantiate(plugin) { [weak self] box, message in
            Task { @MainActor [weak self] in
                self?.finishLoading(plugin, box: box, errorMessage: message, generation: generation)
            }
        }
    }

    /// Nonisolated because the callback arrives on an arbitrary thread.
    private nonisolated static func instantiate(
        _ plugin: AuxPlugin,
        completion: @escaping @Sendable (AuxUnitBox, String?) -> Void
    ) {
        AVAudioUnit.instantiate(with: plugin.componentDescription, options: []) { audioUnit, error in
            completion(AuxUnitBox(unit: audioUnit), error?.localizedDescription)
        }
    }

    private func finishLoading(_ plugin: AuxPlugin, box: AuxUnitBox, errorMessage: String?, generation: Int) {
        guard generation == loadGeneration else { return }
        guard let loaded = box.unit else {
            fail("Couldn't load \(plugin.name): \(errorMessage ?? "not installed")")
            return
        }
        guard Self.acceptsStereo(loaded.auAudioUnit) else {
            fail("\(plugin.name) doesn't support stereo in and out.")
            return
        }
        restoreState(of: plugin, to: loaded)
        unit = loaded
        status = .ready
        onUnitChanged?(loaded)

        // Keep the crash marker for the first moments of rendering, then clear it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.loadGeneration == generation else { return }
                self.userDefaults.set(false, forKey: Keys.loadInProgress)
            }
        }
    }

    private func fail(_ message: String) {
        logger.error("\(message, privacy: .public)")
        userDefaults.set(false, forKey: Keys.loadInProgress)
        status = .failed(message)
    }

    /// `AVAudioEngine.connect` raises an Objective-C exception, which Swift can't catch, when a
    /// unit rejects a format. Check it here so an unsuitable plugin is an error, not a crash.
    private static func acceptsStereo(_ audioUnit: AUAudioUnit) -> Bool {
        guard audioUnit.inputBusses.count > 0, audioUnit.outputBusses.count > 0,
              let stereo = AVAudioFormat(standardFormatWithSampleRate: 48000.0, channels: 2) else { return false }
        do {
            try audioUnit.inputBusses[0].setFormat(stereo)
            try audioUnit.outputBusses[0].setFormat(stereo)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Levels

    /// Set `persist: false` while dragging and call `persistLevels()` when the drag ends.
    public func setSendDB(_ db: Float, persist: Bool = true) {
        sendDB = OutputGain.clamp(db)
        control.setSendDB(sendDB)
        if persist { persistLevels() }
    }

    public func setReturnDB(_ db: Float, persist: Bool = true) {
        returnDB = OutputGain.clamp(db)
        control.setReturnDB(returnDB)
        if persist { persistLevels() }
    }

    public func setMode(_ newMode: AuxMode) {
        mode = newMode
        control.setMode(newMode)
        userDefaults.set(newMode.rawValue, forKey: Keys.mode)
    }

    public func setMuted(_ muted: Bool) {
        isMuted = muted
        control.setMuted(muted)
    }

    public func toggleMute() {
        setMuted(!isMuted)
    }

    /// Shows a level that a MIDI pedal already applied through `control`.
    public func syncSendFromControl() {
        let current = control.currentSendDB
        if current != sendDB { sendDB = current }
    }

    public func persistLevels() {
        // `-∞` is not stored, so the aux never comes back silent after a relaunch.
        if let encoded = OutputGain.encodeForStorage(sendDB) {
            userDefaults.set(encoded, forKey: Keys.sendDB)
        }
        if let encoded = OutputGain.encodeForStorage(returnDB) {
            userDefaults.set(encoded, forKey: Keys.returnDB)
        }
    }

    public func setMIDIChannel(_ channel: Int?) {
        midiChannel = channel.map { max(1, min(16, $0)) }
        if let midiChannel {
            userDefaults.set(midiChannel, forKey: Keys.midiChannel)
        } else {
            userDefaults.removeObject(forKey: Keys.midiChannel)
        }
        onMIDIChannelChanged?(midiChannel)
    }

    // MARK: - Plugin state

    private func stateURL(for plugin: AuxPlugin) -> URL? {
        guard let dir = stateDirectoryURL else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(plugin.stateFilename)
    }

    public func saveState() {
        guard let plugin = selectedPlugin, let state = unit?.auAudioUnit.fullState,
              let url = stateURL(for: plugin) else { return }
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
            try data.write(to: url, options: .atomic)
        } catch {
            logger.error("Couldn't save \(plugin.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func restoreState(of plugin: AuxPlugin, to unit: AVAudioUnit) {
        guard let url = stateURL(for: plugin), let data = try? Data(contentsOf: url),
              let state = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else { return }
        unit.auAudioUnit.fullState = state
    }

    /// A clean quit is not a crash, even if it comes right after loading.
    func prepareForTermination() {
        persistLevels()
        saveState()
        userDefaults.set(false, forKey: Keys.loadInProgress)
    }

    var diagnosticsText: String {
        guard let plugin = selectedPlugin else { return "None" }
        let state: String
        switch status {
        case .empty: state = "not loaded"
        case .loading: state = "loading"
        case .ready: state = "ready"
        case .failed(let message): state = message
        }
        let latencyMs = (unit?.auAudioUnit.latency ?? 0.0) * 1000.0
        return "\(plugin.name) [\(state)], \(mode.displayName), send \(OutputGain.formattedDB(sendDB))\(isMuted ? " (muted)" : ""), "
            + "return \(OutputGain.formattedDB(returnDB)), latency \(String(format: "%.2f", latencyMs)) ms, "
            + "MIDI \(midiChannel.map { "Ch \($0)" } ?? "off")"
    }
}
