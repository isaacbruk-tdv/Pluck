import Foundation

/// How Pluck's stereo signal is placed on the two channels of the chosen output pair.
public enum OutputChannelMode: String, CaseIterable, Identifiable, Sendable {
    case stereo
    /// Left and right summed, on both channels.
    case mono
    /// Left and right summed, on the first channel only.
    case first
    /// Left and right summed, on the second channel only.
    case second

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .stereo: return "Stereo"
        case .mono: return "Mono"
        case .first: return "1"
        case .second: return "2"
        }
    }

    public var helpText: String {
        switch self {
        case .stereo: return "Left on the first output, right on the second."
        case .mono: return "The whole signal in mono on both outputs."
        case .first: return "The whole signal in mono on the first output only."
        case .second: return "The whole signal in mono on the second output only."
        }
    }

    /// Value shared with the render thread.
    var rawTag: UInt32 {
        switch self {
        case .stereo: return 0
        case .mono: return 1
        case .first: return 2
        case .second: return 3
        }
    }
}

/// Output pair (by its zero-based first channel) and how the signal is placed on it.
public struct OutputRouting: Equatable, Sendable {
    public var firstChannel: Int
    public var mode: OutputChannelMode

    public init(firstChannel: Int = 0, mode: OutputChannelMode = .stereo) {
        self.firstChannel = firstChannel
        self.mode = mode
    }

    /// First channels of the pairs a device with `channelCount` outputs offers.
    public static func pairStarts(channelCount: Int) -> [Int] {
        channelCount >= 2 ? Array(stride(from: 0, to: channelCount - 1, by: 2)) : []
    }
}
