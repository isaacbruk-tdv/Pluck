import Accelerate
import Foundation
import SwiftUI

/// Carries the raw guitar signal, before input gain and mute, from the render thread to the tuner.
///
/// - Thread-safety invariant: `write` is only called by the thread that renders the input gain
///   unit. The reader copies the newest samples and discards the copy if the writer, which is far
///   behind it in a buffer this size, could have reached them meanwhile.
final class TunerCapture: @unchecked Sendable {
    /// Lives as long as the app, so the render thread can use it without retaining it.
    static let shared = TunerCapture()

    private static let capacity = 65536
    private static let mask = capacity - 1

    private let samples: UnsafeMutablePointer<Float>
    private let written: UnsafeMutablePointer<PluckAtomicInt64>
    private let enabled: UnsafeMutablePointer<PluckAtomicUInt32>
    private let rateBits: UnsafeMutablePointer<PluckAtomicUInt32>

    init() {
        samples = .allocate(capacity: Self.capacity)
        samples.initialize(repeating: 0, count: Self.capacity)
        written = .allocate(capacity: 1)
        pluck_atomic_i64_init(written, 0)
        enabled = .allocate(capacity: 1)
        pluck_atomic_u32_init(enabled, 0)
        rateBits = .allocate(capacity: 1)
        pluck_atomic_u32_init(rateBits, Float(48000).bitPattern)
    }

    deinit {
        samples.deallocate()
        written.deallocate()
        enabled.deallocate()
        rateBits.deallocate()
    }

    var sampleRate: Double { Double(Float(bitPattern: pluck_atomic_u32_load_relaxed(rateBits))) }
    var writtenCount: Int64 { pluck_atomic_i64_load_acquire(written) }

    func setSampleRate(_ rate: Double) {
        pluck_atomic_u32_store_relaxed(rateBits, Float(rate > 0 ? rate : 48000).bitPattern)
    }

    func setEnabled(_ isEnabled: Bool) {
        pluck_atomic_u32_store_relaxed(enabled, isEnabled ? 1 : 0)
    }

    /// Real-time safe: no locks, no allocations.
    func write(_ source: UnsafePointer<Float>, count: Int) {
        guard pluck_atomic_u32_load_relaxed(enabled) != 0, count > 0, count <= Self.capacity else { return }
        let position = pluck_atomic_i64_load_relaxed(written)
        let start = Int(position) & Self.mask
        let first = min(count, Self.capacity - start)
        (samples + start).update(from: source, count: first)
        if first < count {
            samples.update(from: source + first, count: count - first)
        }
        pluck_atomic_i64_store_release(written, position + Int64(count))
    }

    /// The newest `count` samples, oldest first, or `nil` when there aren't that many yet.
    func latest(_ count: Int) -> [Float]? {
        let end = pluck_atomic_i64_load_acquire(written)
        guard count > 0, count <= Self.capacity / 2, end >= Int64(count) else { return nil }
        let start = Int(end - Int64(count)) & Self.mask
        let first = min(count, Self.capacity - start)
        var copy = [Float](repeating: 0, count: count)
        copy.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            base.update(from: samples + start, count: first)
            if first < count {
                (base + first).update(from: samples, count: count - first)
            }
        }
        let now = pluck_atomic_i64_load_acquire(written)
        return now - end < Int64(Self.capacity / 4) ? copy : nil
    }
}

/// Finds the fundamental of a single string with the YIN method on a low-passed, decimated signal.
/// Covers 38 Hz (below a bass E) to about 1400 Hz.
enum PitchDetector {
    private static let window = 2048
    private static let maxLag = 640
    private static let tapCount = 63
    private static let threshold: Float = 0.15
    /// Root mean square level, about -62 dBFS, under which the string counts as silent.
    private static let silence: Float = 0.0008

    private static func decimation(_ sampleRate: Double) -> Int {
        max(1, Int((sampleRate / 24000).rounded()))
    }

    static func requiredSamples(sampleRate: Double) -> Int {
        (window + maxLag) * decimation(sampleRate) + tapCount - 1
    }

    static func frequency(in samples: [Float], sampleRate: Double) -> Double? {
        let factor = decimation(sampleRate)
        let count = window + maxLag
        guard sampleRate > 0, samples.count >= requiredSamples(sampleRate: sampleRate) else { return nil }

        var signal = [Float](repeating: 0, count: count)
        vDSP_desamp(samples, vDSP_Stride(factor), lowPass(sampleRate: sampleRate), &signal, vDSP_Length(count), vDSP_Length(tapCount))
        var mean: Float = 0
        vDSP_meanv(signal, 1, &mean, vDSP_Length(count))
        var offset = -mean
        vDSP_vsadd(signal, 1, &offset, &signal, 1, vDSP_Length(count))
        var level: Float = 0
        vDSP_rmsqv(signal, 1, &level, vDSP_Length(count))
        guard level > silence else { return nil }

        var difference = [Float](repeating: 0, count: maxLag)
        signal.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for lag in 1..<maxLag {
                vDSP_distancesq(base, 1, base + lag, 1, &difference[lag], vDSP_Length(window))
            }
        }
        var normalized = [Float](repeating: 1, count: maxLag)
        var sum: Float = 0
        for lag in 1..<maxLag {
            sum += difference[lag]
            normalized[lag] = sum > 0 ? difference[lag] * Float(lag) / sum : 1
        }

        let rate = sampleRate / Double(factor)
        var lag = max(2, Int(rate / 1400))
        while lag < maxLag - 1, normalized[lag] >= threshold { lag += 1 }
        while lag < maxLag - 1, normalized[lag + 1] < normalized[lag] { lag += 1 }
        guard lag < maxLag - 1 else { return nil }

        // The true period falls between samples; fit a parabola through the lowest three.
        let before = Double(difference[lag - 1]), lowest = Double(difference[lag]), after = Double(difference[lag + 1])
        let curvature = before - 2 * lowest + after
        let shift = curvature > 0 ? 0.5 * (before - after) / curvature : 0
        return rate / (Double(lag) + shift)
    }

    private static func lowPass(sampleRate: Double) -> [Float] {
        let cutoff = 2 * 2500 / sampleRate
        var taps = (0..<tapCount).map { index -> Double in
            let x = Double(index) - Double(tapCount - 1) / 2
            let sinc = x == 0 ? 1 : sin(.pi * cutoff * x) / (.pi * cutoff * x)
            return sinc * (0.54 - 0.46 * cos(2 * .pi * Double(index) / Double(tapCount - 1)))
        }
        let total = taps.reduce(0, +)
        taps = taps.map { $0 / total }
        return taps.map(Float.init)
    }
}

/// The notes the tuner compares against: the strings of an instrument, or any note.
enum TunerTuning: String, CaseIterable, Identifiable, Sendable {
    case guitar, dropD, halfStepDown, bass, chromatic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .guitar: return "Guitarra"
        case .dropD: return "Guitarra en Drop D"
        case .halfStepDown: return "Guitarra medio tono abajo"
        case .bass: return "Bajo"
        case .chromatic: return "Cromático"
        }
    }

    /// MIDI note of each open string, from the thickest. Empty when any note counts.
    var strings: [Int] {
        switch self {
        case .guitar: return [40, 45, 50, 55, 59, 64]
        case .dropD: return [38, 45, 50, 55, 59, 64]
        case .halfStepDown: return [39, 44, 49, 54, 58, 63]
        case .bass: return [28, 33, 38, 43]
        case .chromatic: return []
        }
    }

    var usesFlats: Bool { self == .halfStepDown }

    /// The string a pitch most likely belongs to.
    func nearestString(to pitch: Double) -> Int? {
        strings.indices.min { abs(Double(strings[$0]) - pitch) < abs(Double(strings[$1]) - pitch) }
    }
}

enum NoteNames {
    private static let sharps = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
    private static let flats = ["C", "D♭", "D", "E♭", "E", "F", "G♭", "G", "A♭", "A", "B♭", "B"]
    private static let solfege = ["C": "Do", "D": "Re", "E": "Mi", "F": "Fa", "G": "Sol", "A": "La", "B": "Si"]

    static func letter(_ note: Int, flats usesFlats: Bool = false) -> String {
        (usesFlats ? flats : sharps)[((note % 12) + 12) % 12]
    }

    /// Mi for E, as notes are named in Spanish.
    static func solfege(_ note: Int, flats usesFlats: Bool = false) -> String {
        let name = letter(note, flats: usesFlats)
        return (solfege[String(name.prefix(1))] ?? "") + name.dropFirst()
    }

    static func octave(_ note: Int) -> Int {
        Int((Double(note) / 12).rounded(.down)) - 1
    }
}

/// A pitch as the note it should be and the distance to it.
struct TunerReading: Equatable, Sendable {
    static let inTuneCents = 3.0

    let frequency: Double
    let noteName: String
    let solfegeName: String
    let octave: Int
    /// Position in the tuning's strings; `nil` in chromatic mode.
    let string: Int?
    /// Negative when flat. Within 50 in chromatic mode; can be more when aiming at a string.
    let cents: Double

    var isInTune: Bool { abs(cents) <= Self.inTuneCents }

    init(frequency: Double, referenceA: Double, tuning: TunerTuning = .chromatic, lockedString: Int? = nil) {
        let pitch = Self.pitch(of: frequency, referenceA: referenceA)
        let locked = lockedString.flatMap { tuning.strings.indices.contains($0) ? $0 : nil }
        string = locked ?? tuning.nearestString(to: pitch)
        let target = string.map { tuning.strings[$0] } ?? Int(pitch.rounded())
        self.frequency = frequency
        noteName = NoteNames.letter(target, flats: tuning.usesFlats)
        solfegeName = NoteNames.solfege(target, flats: tuning.usesFlats)
        octave = NoteNames.octave(target)
        cents = (pitch - Double(target)) * 100
    }

    /// MIDI note number with a fraction.
    static func pitch(of frequency: Double, referenceA: Double) -> Double {
        69 + 12 * log2(frequency / referenceA)
    }
}

/// Steadies the detector: shows the median of recent results, and ignores one stray result.
struct TunerSmoother {
    private var recent: [Double] = []
    private var stray: Double?

    private static func semitones(_ a: Double, _ b: Double) -> Double { abs(12 * log2(a / b)) }

    mutating func add(_ frequency: Double) -> Double? {
        if let last = recent.last, Self.semitones(frequency, last) > 0.6 {
            guard let previous = stray, Self.semitones(frequency, previous) <= 0.6 else {
                stray = frequency
                return nil
            }
            recent = [previous]
        }
        stray = nil
        recent.append(frequency)
        if recent.count > 5 { recent.removeFirst() }
        return recent.sorted()[recent.count / 2]
    }

    mutating func reset() {
        recent = []
        stray = nil
    }
}

@MainActor
public final class TunerModel: ObservableObject {
    static let referenceRange = 430...450
    private static let mutesKey = "pluck.tuner.mutesOutput"
    private static let referenceKey = "pluck.tuner.referenceA"
    private static let tuningKey = "pluck.tuner.tuning"
    /// How long a string must hold its note to be marked as done.
    private static let holdTime: TimeInterval = 0.4

    @Published private(set) var isOpen = false
    @Published private(set) var reading: TunerReading?
    /// False while the last note stays on screen after the string has died away.
    @Published private(set) var isHearing = false
    @Published private(set) var mutesOutput: Bool
    @Published private(set) var referenceA: Int
    @Published private(set) var tuning: TunerTuning
    /// The string the user picked; `nil` finds it from the sound.
    @Published private(set) var lockedString: Int?
    @Published private(set) var tunedStrings: Set<Int> = []

    /// Reports whether the output must be silent for the tuner. Kept apart from the user's own mute.
    var onSilenceChanged: ((Bool) -> Void)?

    private let userDefaults: UserDefaults
    private let capture: TunerCapture
    private var smoother = TunerSmoother()
    private var timer: Timer?
    private var lastCount: Int64 = 0
    private var lastHeard = Date.distantPast
    private var inTuneSince: Date?

    init(userDefaults: UserDefaults, capture: TunerCapture = .shared) {
        self.userDefaults = userDefaults
        self.capture = capture
        tuning = userDefaults.string(forKey: Self.tuningKey).flatMap(TunerTuning.init(rawValue:)) ?? .guitar
        mutesOutput = userDefaults.object(forKey: Self.mutesKey) as? Bool ?? true
        let saved = userDefaults.object(forKey: Self.referenceKey) as? Int ?? 440
        referenceA = min(max(saved, Self.referenceRange.lowerBound), Self.referenceRange.upperBound)
    }

    var silencesOutput: Bool { isOpen && mutesOutput }

    func toggle() { setOpen(!isOpen) }

    func setOpen(_ open: Bool) {
        guard open != isOpen else { return }
        isOpen = open
        reading = nil
        isHearing = false
        lockedString = nil
        tunedStrings = []
        inTuneSince = nil
        smoother.reset()
        lastCount = capture.writtenCount
        capture.setEnabled(open)
        timer?.invalidate()
        timer = nil
        if open {
            let newTimer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
            RunLoop.main.add(newTimer, forMode: .common)
            timer = newTimer
        }
        onSilenceChanged?(silencesOutput)
    }

    func setMutesOutput(_ mutes: Bool) {
        guard mutes != mutesOutput else { return }
        mutesOutput = mutes
        userDefaults.set(mutes, forKey: Self.mutesKey)
        onSilenceChanged?(silencesOutput)
    }

    func setReferenceA(_ hertz: Int) {
        referenceA = min(max(hertz, Self.referenceRange.lowerBound), Self.referenceRange.upperBound)
        userDefaults.set(referenceA, forKey: Self.referenceKey)
        tunedStrings = []
        refreshReading()
    }

    func setTuning(_ newTuning: TunerTuning) {
        guard newTuning != tuning else { return }
        tuning = newTuning
        lockedString = nil
        tunedStrings = []
        userDefaults.set(newTuning.rawValue, forKey: Self.tuningKey)
        refreshReading()
    }

    /// Aims at one string, for one so loose that it sounds closer to its neighbour; again to let go.
    func toggleLock(string: Int) {
        lockedString = lockedString == string ? nil : string
        refreshReading()
    }

    private func makeReading(_ frequency: Double) -> TunerReading {
        TunerReading(frequency: frequency, referenceA: Double(referenceA), tuning: tuning, lockedString: lockedString)
    }

    private func refreshReading() {
        inTuneSince = nil
        reading = reading.map { makeReading($0.frequency) }
    }

    private func markString(from old: TunerReading?, to new: TunerReading, now: Date) {
        guard let string = new.string else { return }
        guard new.isInTune else {
            inTuneSince = nil
            tunedStrings.remove(string)
            return
        }
        if inTuneSince == nil || old?.string != string { inTuneSince = now }
        if let since = inTuneSince, now.timeIntervalSince(since) >= Self.holdTime, !tunedStrings.contains(string) {
            tunedStrings.insert(string)
        }
    }

    func update(now: Date = Date()) {
        let count = capture.writtenCount
        let hasNewAudio = count != lastCount
        lastCount = count
        let rate = capture.sampleRate
        if hasNewAudio,
           let samples = capture.latest(PitchDetector.requiredSamples(sampleRate: rate)),
           let frequency = PitchDetector.frequency(in: samples, sampleRate: rate) {
            lastHeard = now
            if let steady = smoother.add(frequency) {
                let new = makeReading(steady)
                markString(from: reading, to: new, now: now)
                reading = new
                if !isHearing { isHearing = true }
            }
            return
        }
        let quiet = now.timeIntervalSince(lastHeard)
        if quiet > 0.3, isHearing {
            isHearing = false
            inTuneSince = nil
            smoother.reset()
        }
        if quiet > 3, reading != nil { reading = nil }
    }
}

// MARK: - Views

/// Hides the plugin editors while tuning, so they neither show through nor take clicks.
struct HiddenWhileTuning: ViewModifier {
    @ObservedObject var tuner: TunerModel

    func body(content: Content) -> some View {
        content.opacity(tuner.isOpen ? 0 : 1)
    }
}

/// The tuner over the plugin area while it is open.
struct TunerOverlay: View {
    @ObservedObject var tuner: TunerModel
    @ObservedObject var manager: AudioEngineManager

    var body: some View {
        if tuner.isOpen {
            TunerView(
                tuner: tuner,
                isRunning: manager.isRunning,
                canStart: !manager.isBusy && manager.hasAnySupportedPlugin,
                onStart: { manager.startEngine() }
            )
        }
    }
}

/// Large enough to read from a standing position: note, direction and distance.
struct TunerView: View {
    @ObservedObject var tuner: TunerModel
    @ObservedObject var appearance = AppearanceModel.shared
    let isRunning: Bool
    let canStart: Bool
    let onStart: () -> Void

    private var tint: Color {
        guard let reading = tuner.reading, tuner.isHearing else { return PluckTheme.textMuted }
        return reading.isInTune ? PluckTheme.inTune : PluckTheme.warning
    }

    private var message: String {
        guard isRunning else { return "Inicia el audio para afinar" }
        guard let reading = tuner.reading else { return "Toca una cuerda" }
        if reading.isInTune { return "Afinada" }
        return reading.cents < 0 ? "Grave: aprieta" : "Aguda: afloja"
    }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                header
                Spacer(minLength: 8)
                note(size: min(geo.size.height * 0.28, geo.size.width * 0.2, 280))
                Text(message)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundColor(tint)
                    .padding(.top, 4)
                if !isRunning {
                    Button("Iniciar") { onStart() }
                        .controlSize(.large)
                        .disabled(!canStart)
                        .padding(.top, 12)
                }
                Spacer(minLength: 8)
                TunerScale(cents: tuner.reading?.cents, tint: tint)
                    .frame(maxWidth: 820)
                    .frame(height: 76)
                details
                    .padding(.top, 10)
                Spacer(minLength: 8)
                if !tuner.tuning.strings.isEmpty {
                    strings
                }
            }
            .padding(20)
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(PluckTheme.background)
    }

    private var header: some View {
        HStack(spacing: 18) {
            Text("Afinador")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(PluckTheme.text)
            Picker("", selection: Binding(get: { tuner.tuning }, set: { tuner.setTuning($0) })) {
                ForEach(TunerTuning.allCases) { tuning in
                    Text(tuning.title).tag(tuning)
                }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Afinación")
            Spacer()
            Stepper(
                "La = \(tuner.referenceA) Hz",
                value: Binding(get: { tuner.referenceA }, set: { tuner.setReferenceA($0) }),
                in: TunerModel.referenceRange
            )
            .fixedSize()
            Toggle(
                "Silenciar al afinar",
                isOn: Binding(get: { tuner.mutesOutput }, set: { tuner.setMutesOutput($0) })
            )
            .toggleStyle(.checkbox)
            Button("Cerrar") { tuner.setOpen(false) }
                .keyboardShortcut(.cancelAction)
        }
    }

    private var strings: some View {
        HStack(spacing: 10) {
            ForEach(Array(tuner.tuning.strings.enumerated()), id: \.offset) { index, note in
                TunerStringButton(
                    number: tuner.tuning.strings.count - index,
                    name: NoteNames.solfege(note, flats: tuner.tuning.usesFlats),
                    isHeard: tuner.isHearing && tuner.reading?.string == index,
                    isTuned: tuner.tunedStrings.contains(index)
                        || (tuner.isHearing && tuner.reading?.string == index && tuner.reading?.isInTune == true),
                    isLocked: tuner.lockedString == index
                ) {
                    tuner.toggleLock(string: index)
                }
            }
        }
    }

    private func note(size: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(tuner.reading?.solfegeName ?? "–")
                .font(.system(size: size, weight: .bold))
            if let reading = tuner.reading {
                Text("\(reading.noteName)\(reading.octave)")
                    .font(.system(size: size * 0.28, weight: .medium))
                    .opacity(0.7)
            }
        }
        .foregroundColor(tint)
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private var details: some View {
        Text(tuner.reading.map { String(format: "%+.0f cents   %.1f Hz", $0.cents, $0.frequency) } ?? " ")
            .font(.system(size: 17, weight: .medium, design: .monospaced))
            .foregroundColor(PluckTheme.textMuted)
    }
}

/// One string: amber while it sounds out of tune, green once it reaches its note, and it stays green.
private struct TunerStringButton: View {
    let number: Int
    let name: String
    let isHeard: Bool
    let isTuned: Bool
    let isLocked: Bool
    let action: () -> Void

    private var outline: Color {
        if isHeard { return isTuned ? PluckTheme.inTune : PluckTheme.warning }
        return isLocked ? PluckTheme.text : Color.clear
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text(name)
                    .font(.system(size: 19, weight: .bold))
                HStack(spacing: 3) {
                    if isLocked { Image(systemName: "lock.fill").font(.system(size: 9)) }
                    Text("\(number)ª")
                        .font(.system(size: 11, weight: .medium))
                }
                .opacity(0.75)
            }
            .foregroundColor(isTuned ? Color.black.opacity(0.85) : (isHeard ? PluckTheme.warning : PluckTheme.text))
            .frame(width: 74, height: 50)
            .background(RoundedRectangle(cornerRadius: 9).fill(isTuned ? PluckTheme.inTune : PluckTheme.control))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(outline, lineWidth: 2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isLocked ? "Volver a detectar la cuerda sola" : "Afinar solo esta cuerda")
        .accessibilityLabel("Cuerda \(number), \(name)")
        .accessibilityValue(isTuned ? "Afinada" : "")
    }
}

/// Scale from 50 cents flat to 50 sharp, with a marker at the current distance.
private struct TunerScale: View {
    let cents: Double?
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let middle = geo.size.width / 2
            let height = geo.size.height
            ZStack {
                ForEach(-5...5, id: \.self) { step in
                    Capsule()
                        .fill(step == 0 ? PluckTheme.text : PluckTheme.textMuted.opacity(0.6))
                        .frame(width: step == 0 ? 3 : 2, height: step == 0 ? height : height * 0.4)
                        .position(x: middle + CGFloat(step) / 5 * (middle - 8), y: height / 2)
                }
                if let cents {
                    Capsule()
                        .fill(tint)
                        .frame(width: 12, height: height * 0.86)
                        .position(x: middle + CGFloat(max(-50, min(50, cents)) / 50) * (middle - 8), y: height / 2)
                        .animation(.linear(duration: 0.08), value: cents)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Title-bar button, so the tuner can be reached with the sidebar hidden.
struct TunerButton: View {
    @ObservedObject var tuner: TunerModel

    var body: some View {
        TitleBarIconButton(
            systemImage: "tuningfork",
            title: tuner.isOpen ? "Cerrar afinador" : "Afinador",
            shortcut: ["⌘", "T"],
            tint: tuner.isOpen ? PluckTheme.live : nil
        ) {
            tuner.toggle()
        }
    }
}

struct TunerMenuItem: View {
    @ObservedObject var tuner: TunerModel

    var body: some View {
        Button(tuner.isOpen ? "Cerrar afinador" : "Afinador") { tuner.toggle() }
            .keyboardShortcut("t", modifiers: [.command])
    }
}
