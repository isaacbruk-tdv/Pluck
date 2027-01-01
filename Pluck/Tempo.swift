import AudioToolbox
import AVFoundation
import SwiftUI

/// The tempo plugins read from their render threads.
final class TempoClock: @unchecked Sendable {
    /// Lives as long as the app: plugins keep a plain pointer to it.
    static let shared = TempoClock()

    private let bits: UnsafeMutablePointer<PluckAtomicUInt32>

    init(bpm: Double = 120) {
        bits = .allocate(capacity: 1)
        pluck_atomic_u32_init(bits, Float(bpm).bitPattern)
    }

    deinit { bits.deallocate() }

    var bpm: Double { Double(Float(bitPattern: pluck_atomic_u32_load_relaxed(bits))) }

    func set(_ bpm: Double) {
        pluck_atomic_u32_store_relaxed(bits, Float(bpm).bitPattern)
    }

    /// Gives `node`'s plugin a host tempo, as a DAW with its transport stopped does. Call it before
    /// the engine starts. `self` must outlive the plugin, as `shared` does.
    func connect(to node: AVAudioUnit) {
        node.auAudioUnit.musicalContextBlock = { [self] tempo, numerator, denominator, beat, offset, downbeat in
            tempo?.pointee = bpm
            numerator?.pointee = 4
            denominator?.pointee = 4
            beat?.pointee = 0
            offset?.pointee = 0
            downbeat?.pointee = 0
            return true
        }
        // Version 2 plugins, like Helix, ask through these callbacks.
        guard !node.auAudioUnit.componentDescription.isVersion3 else { return }
        var callbacks = HostCallbackInfo(
            hostUserData: Unmanaged.passUnretained(self).toOpaque(),
            beatAndTempoProc: { userData, beat, tempo in
                guard let userData else { return kAudioUnitErr_CannotDoInCurrentContext }
                beat?.pointee = 0
                tempo?.pointee = Unmanaged<TempoClock>.fromOpaque(userData).takeUnretainedValue().bpm
                return noErr
            },
            musicalTimeLocationProc: { _, offset, numerator, denominator, downbeat in
                offset?.pointee = 0
                numerator?.pointee = 4
                denominator?.pointee = 4
                downbeat?.pointee = 0
                return noErr
            },
            transportStateProc: nil,
            transportStateProc2: nil
        )
        AudioUnitSetProperty(
            node.audioUnit, kAudioUnitProperty_HostCallbacks, kAudioUnitScope_Global, 0,
            &callbacks, UInt32(MemoryLayout<HostCallbackInfo>.size)
        )
    }
}

private extension AudioComponentDescription {
    var isVersion3: Bool {
        componentFlags & AudioComponentFlags.isV3AudioUnit.rawValue != 0
    }
}

/// Works out a tempo from taps.
struct TapTempo {
    static let range = 30.0...300.0
    /// A longer wait starts a new count.
    private static let pause = 2.0

    private var taps: [TimeInterval] = []

    /// The tempo so far, or `nil` until the second tap.
    mutating func tap(at time: TimeInterval) -> Double? {
        if let last = taps.last {
            let gap = time - last
            // Two contacts of one press, not two taps.
            if gap >= 0, gap < 0.1 { return nil }
            if gap < 0 || gap > Self.pause {
                taps = []
            } else if let first = taps.first, taps.count > 1 {
                let average = (last - first) / Double(taps.count - 1)
                // A clearly different beat is a new tempo, so the old taps don't drag it.
                if abs(gap - average) > average * 0.3 { taps = [last] }
            }
        }
        taps.append(time)
        if taps.count > 6 { taps.removeFirst() }
        guard let first = taps.first, taps.count > 1 else { return nil }
        let bpm = 60 * Double(taps.count - 1) / (time - first)
        return min(max(bpm, Self.range.lowerBound), Self.range.upperBound)
    }
}

@MainActor
public final class TempoModel: ObservableObject {
    private static let key = "pluck.tempo"

    @Published private(set) var bpm: Double
    /// Changes with every tap, to blink.
    @Published private(set) var tapCount = 0

    private let userDefaults: UserDefaults
    private let clock: TempoClock
    private var tapTempo = TapTempo()

    init(userDefaults: UserDefaults, clock: TempoClock = .shared) {
        self.userDefaults = userDefaults
        self.clock = clock
        let saved = userDefaults.object(forKey: Self.key) as? Double ?? 120
        bpm = min(max(saved, TapTempo.range.lowerBound), TapTempo.range.upperBound)
        clock.set(bpm)
    }

    func tap(at time: TimeInterval = CFAbsoluteTimeGetCurrent()) {
        tapCount += 1
        if let tapped = tapTempo.tap(at: time) { setBPM(tapped) }
    }

    func setBPM(_ value: Double) {
        let limited = min(max(value, TapTempo.range.lowerBound), TapTempo.range.upperBound)
        bpm = (limited * 10).rounded() / 10
        clock.set(bpm)
        userDefaults.set(bpm, forKey: Self.key)
    }
}

// MARK: - Views

/// Tempo in the sidebar: tap it or step it.
struct TempoSection: View {
    @ObservedObject var tempo: TempoModel
    @ObservedObject var appearance = AppearanceModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Tempo")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(PluckTheme.textMuted)
            HStack(spacing: 10) {
                Button {
                    tempo.tap()
                } label: {
                    Text("Tap")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(PluckTheme.text)
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background(RoundedRectangle(cornerRadius: 8).fill(PluckTheme.control))
                        .overlay(TapFlash(count: tempo.tapCount))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Marca el tempo con varios clics, o mapea Tap Tempo a tu pedal en el panel MIDI")
                Stepper(
                    value: Binding(get: { tempo.bpm.rounded() }, set: { tempo.setBPM($0) }),
                    in: TapTempo.range,
                    step: 1
                ) {
                    Text(String(format: "%.1f BPM", tempo.bpm))
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundColor(PluckTheme.text)
                }
                .fixedSize()
                .accessibilityLabel("Tempo")
            }
        }
    }
}

/// Lights up on each tap and fades.
private struct TapFlash: View {
    let count: Int
    @State private var isLit = false

    var body: some View {
        RoundedRectangle(cornerRadius: 8)
            .strokeBorder(PluckTheme.live, lineWidth: 2)
            .opacity(isLit ? 1 : 0)
            .onChange(of: count) { _ in
                isLit = true
                withAnimation(.easeOut(duration: 0.25)) { isLit = false }
            }
            .allowsHitTesting(false)
    }
}

/// Tempo in the title bar, so it can be seen and tapped with the sidebar hidden.
struct TempoButton: View {
    @ObservedObject var tempo: TempoModel

    var body: some View {
        Button {
            tempo.tap()
        } label: {
            Text("\(Int(tempo.bpm.rounded())) BPM")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundColor(.secondary)
                .padding(.horizontal, 7)
                .frame(height: 24)
                .overlay(TapFlash(count: tempo.tapCount))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Tap Tempo")
        .accessibilityLabel("Tap Tempo")
        .accessibilityValue("\(Int(tempo.bpm.rounded())) BPM")
    }
}
