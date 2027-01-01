import AudioToolbox
import Foundation

enum HostedPlugin: String, Codable, CaseIterable, Sendable {
    case helix, aux
}

/// A plugin parameter that can be mapped, such as Switch 1 in Helix or Mix in BigSky.
struct PluginParameter: Hashable, Identifiable, Sendable {
    let plugin: HostedPlugin
    let address: UInt64
    let name: String

    var id: String { "\(plugin.rawValue)-\(address)" }
}

/// Where a mapped button or pedal goes.
enum MIDIRouteDestination: Equatable, Codable, Sendable {
    case controlChange(UInt8)
    /// The name is kept to show it while the plugin isn't loaded.
    case parameter(HostedPlugin, address: UInt64, name: String)
}

/// One thing a button moves, with its range. Inverted swaps the ends, so that two targets of the
/// same button take turns.
struct MIDIRouteTarget: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    var destination: MIDIRouteDestination
    /// 0 to 1.
    var minimum: Double
    var maximum: Double
    var isInverted: Bool

    init(
        id: UUID = UUID(),
        destination: MIDIRouteDestination,
        minimum: Double = 0,
        maximum: Double = 1,
        isInverted: Bool = false
    ) {
        self.id = id
        self.destination = destination
        self.minimum = min(max(minimum, 0), 1)
        self.maximum = min(max(maximum, 0), 1)
        self.isInverted = isInverted
    }

    /// Position in the destination's range for `position` of the button or pedal, both 0 to 1.
    func value(at position: Double) -> Double {
        let position = min(max(position, 0), 1)
        return minimum + (maximum - minimum) * (isInverted ? 1 - position : position)
    }
}

enum MIDIRouteMode: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Each press changes it.
    case alternate
    /// On while the button is held.
    case hold
    /// Follows an expression pedal or knob.
    case pedal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .alternate: return "Alternar"
        case .hold: return "Mientras lo pisas"
        case .pedal: return "Pedal de expresión"
        }
    }

    static func modes(for kind: MIDIMappingKind) -> [MIDIRouteMode] {
        switch kind {
        case .controlChange: return allCases
        case .note: return [.alternate, .hold]
        case .programChange: return [.alternate]
        }
    }
}

/// A button or pedal and everything it moves.
struct MIDIRoute: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    let source: MIDIControlBinding
    var mode: MIDIRouteMode
    var targets: [MIDIRouteTarget]
    /// The button sends 0 when pressed, so 0 counts as a press and not as its release.
    let pressesWithZero: Bool

    init(
        id: UUID = UUID(),
        source: MIDIControlBinding,
        mode: MIDIRouteMode = .alternate,
        targets: [MIDIRouteTarget]? = nil,
        pressesWithZero: Bool = false
    ) {
        self.id = id
        self.source = source
        self.mode = mode
        self.pressesWithZero = pressesWithZero
        // CC 69 changes snapshots in Helix; a note or program with that number shouldn't.
        let controller = source.kind != .controlChange && source.number == 69 ? 70 : source.number
        self.targets = targets ?? [MIDIRouteTarget(destination: .controlChange(controller))]
    }

    private enum CodingKeys: String, CodingKey {
        case id, source, mode, targets, pressesWithZero
        /// The only target in 1.4.2.
        case outputCC
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let oldOutput = try values.decodeIfPresent(UInt8.self, forKey: .outputCC)
        self.init(
            id: try values.decode(UUID.self, forKey: .id),
            source: try values.decode(MIDIControlBinding.self, forKey: .source),
            mode: try values.decodeIfPresent(MIDIRouteMode.self, forKey: .mode) ?? .alternate,
            targets: try values.decodeIfPresent([MIDIRouteTarget].self, forKey: .targets)
                ?? oldOutput.map { [MIDIRouteTarget(destination: .controlChange($0))] },
            pressesWithZero: try values.decodeIfPresent(Bool.self, forKey: .pressesWithZero) ?? false
        )
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(source, forKey: .source)
        try values.encode(mode, forKey: .mode)
        try values.encode(targets, forKey: .targets)
        try values.encode(pressesWithZero, forKey: .pressesWithZero)
    }

    func isPress(_ message: MIDIMessage) -> Bool {
        guard source.matches(message) else { return false }
        switch source.kind {
        case .controlChange: return message.data2 > 0 || pressesWithZero
        case .note: return message.statusType == 0x90 && message.data2 > 0
        case .programChange: return true
        }
    }
}

/// The routes with their current state. Used under `MIDISink`'s lock.
struct MIDIRouteBank {
    /// A second press sooner than this is the contact bouncing.
    private static let bounceNanoseconds: UInt64 = 40_000_000

    private struct Entry {
        var route: MIDIRoute
        var isOn = false
        var lastPress: UInt64?
    }

    private var entries: [Entry] = []

    /// Keeps the state of the routes that stay.
    mutating func set(_ routes: [MIDIRoute]) {
        entries = routes.map { route in
            guard var kept = entries.first(where: { $0.route.id == route.id }) else { return Entry(route: route) }
            kept.route = route
            return kept
        }
    }

    func index(for message: MIDIMessage) -> Int? {
        entries.firstIndex { $0.route.source.matches(message) }
    }

    func targets(at index: Int) -> [MIDIRouteTarget] { entries[index].route.targets }

    /// Where the button or pedal stands after `message`, or `nil` when it changes nothing.
    mutating func position(at index: Int, for message: MIDIMessage, now: UInt64) -> Double? {
        let entry = entries[index]
        switch entry.route.mode {
        case .pedal:
            return Double(message.data2) / 127
        case .hold:
            if entry.route.source.kind == .note { return entry.route.isPress(message) ? 1 : 0 }
            return message.data2 >= 64 ? 1 : 0
        case .alternate:
            guard entry.route.isPress(message) else { return nil }
            if let last = entry.lastPress, now >= last, now - last < Self.bounceNanoseconds { return nil }
            entries[index].lastPress = now
            return entry.isOn ? 0 : 1
        }
    }

    mutating func confirm(at index: Int, position: Double) {
        entries[index].isOn = position >= 0.5
    }
}

/// Lets the CoreMIDI thread move a plugin parameter; `AUParameter.setValue` may be called there.
struct ParameterHandle: @unchecked Sendable {
    let parameter: AUParameter

    /// `position` is 0 to 1 of the parameter's own range.
    func set(_ position: Double) {
        let low = parameter.minValue, high = parameter.maxValue
        parameter.setValue(low + (high - low) * AUValue(position), originator: nil)
    }
}
