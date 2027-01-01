import Foundation

/// A pedal button that can't alternate by itself, such as one that always sends the same value or
/// only holds 127 while pressed. Each press sends Helix 127 and 0 in turn.
struct MIDILatch: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    let source: MIDIControlBinding
    /// The CC that Helix receives, on the same channel.
    var outputCC: UInt8
    /// The button sends 0 when pressed, so 0 counts as a press and not as its release.
    let pressesWithZero: Bool

    init(id: UUID = UUID(), source: MIDIControlBinding, outputCC: UInt8? = nil, pressesWithZero: Bool = false) {
        self.id = id
        self.source = source
        self.pressesWithZero = pressesWithZero
        if let outputCC {
            self.outputCC = outputCC & 0x7F
        } else if source.kind != .controlChange, source.number == 69 {
            // CC 69 changes snapshots in Helix; a note or program with that number shouldn't.
            self.outputCC = 70
        } else {
            self.outputCC = source.number
        }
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

/// The latches with their current state. Used under `MIDISink`'s lock.
struct MIDILatchBank {
    /// A second press sooner than this is the contact bouncing.
    private static let bounceNanoseconds: UInt64 = 40_000_000

    private struct Entry {
        var latch: MIDILatch
        var isOn = false
        var lastPress: UInt64?
    }

    private var entries: [Entry] = []

    /// Keeps the state of the latches that stay.
    mutating func set(_ latches: [MIDILatch]) {
        entries = latches.map { latch in
            guard var kept = entries.first(where: { $0.latch.id == latch.id }) else { return Entry(latch: latch) }
            kept.latch = latch
            return kept
        }
    }

    func index(for message: MIDIMessage) -> Int? {
        entries.firstIndex { $0.latch.source.matches(message) }
    }

    /// What to send Helix for `message`, or `nil` for a release or a bounce.
    mutating func output(at index: Int, for message: MIDIMessage, now: UInt64) -> MIDIMessage? {
        let entry = entries[index]
        guard entry.latch.isPress(message) else { return nil }
        if let last = entry.lastPress, now >= last, now - last < Self.bounceNanoseconds { return nil }
        entries[index].lastPress = now
        return .controlChange(
            channel: message.channel,
            controller: entry.latch.outputCC,
            value: entry.isOn ? 0 : 127
        )
    }

    mutating func flip(at index: Int) {
        entries[index].isOn.toggle()
    }
}
