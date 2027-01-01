import SwiftUI
import AppKit

/// Pluck's sidebar, laid out in the order the guitar signal travels: Input, Helix, Aux, Output.
struct SignalChainSidebar: View {
    static let width: CGFloat = 272

    @ObservedObject var manager: AudioEngineManager
    @ObservedObject var appearance = AppearanceModel.shared

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        startButton
                        statusLine
                    }
                    banners
                    chain
                    TempoSection(tempo: manager.tempoModel)
                    bufferSection
                }
                .frame(width: Self.width - 32)
                .padding(16)
            }
            .clipped()

            logoFooter
            Rectangle().fill(PluckTheme.line).frame(height: 1)
            // Far from Start on purpose: a slip here silences the show.
            panicButton
        }
        .frame(width: Self.width)
        .fixedSize(horizontal: true, vertical: false)
        .background(PluckTheme.background)
        .layoutPriority(1)
    }

    // MARK: - Transport

    private var canStart: Bool { !manager.isBusy && manager.hasAnySupportedPlugin }

    private var startButton: some View {
        Button {
            if manager.isRunning {
                manager.stopEngine()
            } else {
                manager.startEngine()
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: manager.isRunning ? "stop.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                Text(manager.isRunning ? "Stop" : (manager.engineState == .starting ? "Starting…" : "Start"))
                    .font(.system(size: 14, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .foregroundColor(startForeground)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(canStart && !manager.isRunning ? PluckTheme.live : PluckTheme.control)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canStart)
        // ⌃Space lives in the Engine menu so it still works while the sidebar is collapsed.
        .help(manager.isRunning ? "Stop audio engine (⌃Space)" : "Start audio engine (⌃Space)")
        .accessibilityLabel(manager.isRunning ? "Stop Audio Engine" : "Start Audio Engine")
    }

    private var startForeground: Color {
        if !canStart { return PluckTheme.textMuted }
        return manager.isRunning ? PluckTheme.text : PluckTheme.onLive
    }

    @ViewBuilder private var statusLine: some View {
        if manager.isRunning {
            HStack(spacing: 6) {
                Circle().fill(PluckTheme.live).frame(width: 7, height: 7)
                Text("Live").font(.system(size: 12, weight: .semibold)).foregroundColor(PluckTheme.live)
                if let mode = manager.activeTransportMode {
                    Text(mode.badgeText)
                        .font(.system(size: 12))
                        .foregroundColor(mode.isDirect ? PluckTheme.textMuted : PluckTheme.warning)
                        .help(mode.diagnosticsText)
                }
                Spacer(minLength: 4)
                if let latencyMs = manager.estimatedRoundTripLatencyMs {
                    Text(String(format: "%.1f ms", latencyMs))
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundColor(PluckTheme.text)
                        .help(String(
                            format: "Estimated round trip (plugin: %.2f ms) at %@ kHz",
                            manager.pluginLatencyMs ?? 0.0,
                            CPUMeter.formatSampleRateKHz(manager.activeSampleRate ?? 48000)
                        ))
                }
            }
            if case .buffered(let reason?)? = manager.activeTransportMode {
                Text("Slower path: \(reason)")
                    .font(.system(size: 11))
                    .foregroundColor(PluckTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text(manager.statusMessage)
                .font(.system(size: 12))
                .foregroundColor(manager.engineState.isError ? PluckTheme.danger : PluckTheme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var banners: some View {
        if manager.micPermissionDenied {
            VStack(alignment: .leading, spacing: 6) {
                banner("Pluck needs microphone access to hear your guitar.")
                Button("Open Privacy Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .controlSize(.small)
            }
        }
        if manager.hasAcousticFeedbackRisk {
            banner("Built-in mic and speakers will feed back. Use headphones or your interface.")
        }
    }

    private func banner(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundColor(PluckTheme.warning)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(PluckTheme.warning.opacity(0.12)))
    }

    // MARK: - Signal chain

    private var chain: some View {
        VStack(alignment: .leading, spacing: 0) {
            InputStage(manager: manager, gainModel: manager.inputGainModel)
            ChainStage(
                title: manager.hasAnySupportedPlugin ? manager.selectedPlugin.shortName : "Helix",
                systemImage: "slider.horizontal.3",
                tint: manager.isBypassed || !manager.isRunning ? PluckTheme.textMuted : PluckTheme.helix,
                lineTint: manager.isRunning ? PluckTheme.live : PluckTheme.textMuted
            ) {
                PluckPillButton(
                    title: manager.isBypassed ? "Bypassed" : "Bypass",
                    isOn: manager.isBypassed,
                    onColor: PluckTheme.warning,
                    help: "Bypass plugin processing"
                ) {
                    manager.toggleBypass()
                }
            } content: {
                EmptyView()
            }
            AuxStage(model: manager.auxSendModel, isRunning: manager.isRunning)
            OutputStage(manager: manager, gainModel: manager.outputGainModel)
        }
    }

    // MARK: - Buffer and panic

    private var bufferSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Buffer")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(PluckTheme.textMuted)
            HStack(spacing: 2) {
                ForEach(AudioEngineManager.availableBufferSizes, id: \.self) { size in
                    let isSelected = manager.selectedBufferSize == size
                    Button {
                        manager.selectedBufferSize = size
                    } label: {
                        Text("\(size)")
                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular, design: .monospaced))
                            .foregroundColor(isSelected ? PluckTheme.text : PluckTheme.textMuted)
                            .frame(maxWidth: .infinity)
                            .frame(height: 26)
                            .background(RoundedRectangle(cornerRadius: 6).fill(isSelected ? PluckTheme.control : Color.clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(size) samples")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(RoundedRectangle(cornerRadius: 8).fill(PluckTheme.raised))

            if !AudioEngineManager.availableBufferSizes.contains(manager.selectedBufferSize) {
                Text("Your interface is using \(manager.selectedBufferSize) samples.")
                    .font(.system(size: 11))
                    .foregroundColor(PluckTheme.textMuted)
            }
        }
    }

    private var logoFooter: some View {
        SidebarLogo(maxHeight: 64)
            .frame(maxWidth: .infinity)
            .frame(height: 64)
            .overlay(alignment: .bottomTrailing) {
                PluckIconButton(systemImage: "paintpalette", help: "Change the colors and the logo") {
                    AppearancePanelController.shared.show()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contextMenu {
                Button("Choose Logo…") { AppearanceModel.shared.chooseLogo() }
                Button("Use Pluck Logo") { AppearanceModel.shared.removeLogo() }
                Divider()
                Button("Appearance…") { AppearancePanelController.shared.show() }
            }
    }

    private var panicButton: some View {
        Button {
            manager.stopEngine()
        } label: {
            Text("Panic")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(PluckTheme.danger)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 8).fill(PluckTheme.danger.opacity(0.13)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // ⌘. lives in the Engine menu so it still works while the sidebar is collapsed.
        .help("Stop the engine and silence all audio (⌘.)")
        .accessibilityLabel("Panic: Immediately Stop Engine and Silence Audio")
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

// MARK: - Stages

/// Icon tile that marks a stage on the signal line.
private struct StageTile: View {
    @ObservedObject var appearance = AppearanceModel.shared
    let systemImage: String
    let tint: Color

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(tint)
            .frame(width: 26, height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(PluckTheme.raised))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(tint.opacity(0.55), lineWidth: 1))
    }
}

/// One block of the chain: an icon tile on the signal line, a title, a control and its settings.
private struct ChainStage<Trailing: View, Content: View>: View {
    let title: String
    let systemImage: String
    let tint: Color
    let lineTint: Color
    let isLast: Bool
    let trailing: Trailing
    let content: Content

    init(
        title: String,
        systemImage: String,
        tint: Color,
        lineTint: Color? = nil,
        isLast: Bool = false,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.lineTint = lineTint ?? tint
        self.isLast = isLast
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StageTile(systemImage: systemImage, tint: tint)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(PluckTheme.text)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    trailing
                }
                .frame(height: 26)
                content
            }
            .padding(.bottom, isLast ? 0 : 18)
        }
        .background(alignment: .leading) {
            if !isLast {
                Rectangle()
                    .fill(lineTint.opacity(0.45))
                    .frame(width: 1.5)
                    .padding(.leading, 12.25)
                    .padding(.top, 26)
            }
        }
    }
}

private struct InputStage: View {
    @ObservedObject var appearance = AppearanceModel.shared
    @ObservedObject var manager: AudioEngineManager
    @ObservedObject var gainModel: InputGainModel
    @State private var channelNames: [String] = []

    private func channelLabel(_ channel: Int) -> String {
        guard channelNames.indices.contains(channel), !channelNames[channel].isEmpty else { return "\(channel + 1)" }
        return "\(channel + 1) · \(channelNames[channel])"
    }

    private var isPlaybackReturn: Bool {
        channelNames.indices.contains(manager.selectedInputChannel) &&
            CoreAudioHelper.isPlaybackReturnChannel(named: channelNames[manager.selectedInputChannel])
    }

    private var channelPicker: some View {
        Picker("", selection: $manager.selectedInputChannel) {
            if let channels = manager.selectedInputDevice?.inputChannels, channels > 0 {
                ForEach(0..<channels, id: \.self) { channel in
                    Text(channelLabel(channel)).tag(channel)
                }
            } else {
                Text("—").tag(0)
            }
        }
        .labelsHidden()
        .help("Input channel")
        .accessibilityLabel("Input Channel")
    }

    var body: some View {
        ChainStage(
            title: "Input",
            systemImage: "waveform",
            tint: gainModel.isMuted ? PluckTheme.danger : (manager.isRunning ? PluckTheme.live : PluckTheme.textMuted)
        ) {
            if !gainModel.isMuted, let badge = InputGain.compactBadge(gainModel.gainDB) {
                TrimBadge(text: badge)
            }
            PluckPillButton(title: "Mute", isOn: gainModel.isMuted, help: "Mute the guitar; Helix tails ring out") {
                gainModel.toggleMute()
            }
        } content: {
            HStack(spacing: 6) {
                Picker("", selection: $manager.selectedInputDevice) {
                    if let disconnected = manager.disconnectedInputDevice {
                        Text("\(disconnected.name) (Disconnected)").tag(nil as AudioDevice?)
                    } else {
                        Text("None").tag(nil as AudioDevice?)
                    }
                    ForEach(manager.availableDevices.filter { $0.inputChannels > 0 }, id: \.self) { device in
                        Text(device.name).tag(device as AudioDevice?)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .accessibilityLabel("Input Device")

                if channelNames.isEmpty {
                    channelPicker.frame(width: 54)
                }
            }
            .task(id: manager.selectedInputDevice) {
                let device = manager.selectedInputDevice
                channelNames = device.map {
                    CoreAudioHelper.getChannelNames(deviceID: $0.deviceID, count: $0.inputChannels, isInput: true)
                } ?? []
            }
            if !channelNames.isEmpty {
                channelPicker.frame(maxWidth: .infinity)
            }
            if isPlaybackReturn {
                Text("This channel is a copy of what your Mac plays, so it will feed back. Pick your guitar's input.")
                    .font(.system(size: 11))
                    .foregroundColor(PluckTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ChainMeter(model: manager.meterModel, isInput: true)
        }
    }
}

/// The aux stage redraws with its routing: in line for Series; on a side branch, with Helix running
/// straight to the output, for Parallel and Send.
private struct AuxStage: View {
    @ObservedObject var appearance = AppearanceModel.shared
    @ObservedObject var model: AuxSendModel
    let isRunning: Bool

    private var signalTint: Color { isRunning ? PluckTheme.live : PluckTheme.textMuted }

    private var tint: Color {
        guard model.status == .ready else { return PluckTheme.textMuted.opacity(0.5) }
        if model.isMuted { return PluckTheme.danger }
        return isRunning ? PluckTheme.aux : PluckTheme.textMuted
    }

    private var title: String {
        model.status == .ready ? (model.selectedPlugin?.name ?? "Aux") : "Aux"
    }

    var body: some View {
        if model.status == .ready && model.mode != .series {
            branched
        } else {
            // Helix still reaches the output when the aux is empty or muted, so the line stays lit.
            ChainStage(title: title, systemImage: "arrow.triangle.branch", tint: tint, lineTint: signalTint) {
                trailing
            } content: {
                if model.status == .ready {
                    routingPicker
                }
            }
        }
    }

    private var branched: some View {
        HStack(alignment: .top, spacing: 10) {
            StageTile(systemImage: "arrow.triangle.branch", tint: tint)
                .padding(.leading, AuxBranchShape.indent)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(PluckTheme.text)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    trailing
                }
                .frame(height: 26)
                routingPicker
                Text(model.mode == .send ? "Send \(OutputGain.formattedDB(model.sendDB))" : "Full signal")
                    .font(.system(size: 11))
                    .foregroundColor(PluckTheme.textMuted)
            }
            .padding(.bottom, 24)
        }
        .background(
            ZStack {
                AuxBranchShape(part: .direct)
                    .stroke(signalTint.opacity(0.45), lineWidth: 1.5)
                AuxBranchShape(part: .branch)
                    .stroke(
                        tint.opacity(0.6),
                        style: StrokeStyle(lineWidth: 1.5, dash: model.mode == .send ? [4, 3] : [])
                    )
            }
        )
    }

    @ViewBuilder private var trailing: some View {
        if model.status == .ready {
            PluckPillButton(title: "Mute", isOn: model.isMuted, help: "Take the plugin out; its tail rings out") {
                model.toggleMute()
            }
        } else {
            Text("Empty")
                .font(.system(size: 11))
                .foregroundColor(PluckTheme.textMuted)
        }
    }

    private var routingPicker: some View {
        Picker("", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
            ForEach(AuxMode.allCases) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .controlSize(.small)
        .labelsHidden()
        .tint(PluckTheme.aux)
        .help(model.mode.helpText)
        .accessibilityLabel("Aux Routing")
    }
}

/// Lines beside a branched aux: Helix straight down to the output, and the path that leaves it,
/// goes through the aux tile and joins again below.
private struct AuxBranchShape: Shape {
    enum Part: Sendable { case direct, branch }

    static let indent: CGFloat = 30
    private static let lineX: CGFloat = 13
    private static let tileSize: CGFloat = 26

    let part: Part

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let x = rect.minX + Self.lineX
        switch part {
        case .direct:
            path.move(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
        case .branch:
            let tileLeft = rect.minX + Self.indent
            let tileCentre = tileLeft + Self.tileSize / 2
            let tileMiddle = rect.minY + Self.tileSize / 2
            path.move(to: CGPoint(x: x, y: rect.minY))
            path.addQuadCurve(to: CGPoint(x: tileLeft, y: tileMiddle), control: CGPoint(x: x, y: tileMiddle))
            path.move(to: CGPoint(x: tileCentre, y: rect.minY + Self.tileSize))
            path.addLine(to: CGPoint(x: tileCentre, y: rect.maxY - 22))
            path.addQuadCurve(
                to: CGPoint(x: x, y: rect.maxY - 4),
                control: CGPoint(x: tileCentre, y: rect.maxY - 4)
            )
        }
        return path
    }
}

private struct OutputStage: View {
    @ObservedObject var appearance = AppearanceModel.shared
    @ObservedObject var manager: AudioEngineManager
    @ObservedObject var gainModel: OutputGainModel
    @State private var channelNames: [String] = []

    private var pairStarts: [Int] {
        OutputRouting.pairStarts(channelCount: manager.selectedOutputDevice?.outputChannels ?? 0)
    }

    /// "5-6 · UR22C Mix L", or just "5-6" when the driver names nothing.
    private func pairLabel(_ start: Int) -> String {
        let numbers = "\(start + 1)-\(start + 2)"
        guard channelNames.indices.contains(start), !channelNames[start].isEmpty else { return numbers }
        return "\(numbers) · \(channelNames[start])"
    }

    private var pairSelection: Binding<Int> {
        Binding(
            get: { pairStarts.contains(manager.outputRouting.firstChannel) ? manager.outputRouting.firstChannel : 0 },
            set: { manager.outputRouting.firstChannel = $0 }
        )
    }

    var body: some View {
        ChainStage(
            title: "Output",
            systemImage: "speaker.wave.2.fill",
            tint: gainModel.isMuted ? PluckTheme.danger : (manager.isRunning ? PluckTheme.live : PluckTheme.textMuted),
            isLast: true
        ) {
            if !gainModel.isMuted, let badge = OutputGain.compactBadge(gainModel.gainDB) {
                TrimBadge(text: badge)
            }
            PluckPillButton(title: "Mute", isOn: gainModel.isMuted, help: "Mute everything, Helix and aux") {
                gainModel.toggleMute()
            }
        } content: {
            Picker("", selection: $manager.selectedOutputDevice) {
                if let disconnected = manager.disconnectedOutputDevice {
                    Text("\(disconnected.name) (Disconnected)").tag(nil as AudioDevice?)
                } else {
                    Text("None").tag(nil as AudioDevice?)
                }
                ForEach(manager.availableDevices.filter { $0.outputChannels > 0 }, id: \.self) { device in
                    Text(device.name).tag(device as AudioDevice?)
                }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Output Device")
            .task(id: manager.selectedOutputDevice) {
                let device = manager.selectedOutputDevice
                channelNames = device.map {
                    CoreAudioHelper.getChannelNames(deviceID: $0.deviceID, count: $0.outputChannels, isInput: false)
                } ?? []
            }
            if manager.selectedOutputDevice?.isMultiOutput != true {
                if pairStarts.count > 1 {
                    Picker("", selection: pairSelection) {
                        ForEach(pairStarts, id: \.self) { start in
                            Text(pairLabel(start)).tag(start)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                    .help("Output pair")
                    .accessibilityLabel("Output Pair")
                }
                if !pairStarts.isEmpty {
                    Picker("", selection: $manager.outputRouting.mode) {
                        ForEach(OutputChannelMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .labelsHidden()
                    .help(manager.outputRouting.mode.helpText)
                    .accessibilityLabel("Output Channels")
                }
            }
            ChainMeter(model: manager.meterModel, isInput: false)
        }
    }
}

private struct TrimBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, design: .monospaced))
            .foregroundColor(PluckTheme.textMuted)
            .lineLimit(1)
            .fixedSize()
    }
}

/// Level bar that observes the 30 Hz meter model by itself, so nothing else redraws with it.
private struct ChainMeter: View {
    @ObservedObject var appearance = AppearanceModel.shared
    @ObservedObject var model: AudioMeterModel
    let isInput: Bool

    private var db: Float { isInput ? model.inputDB : model.outputDB }
    private var isClipped: Bool {
        isInput ? (model.inputClipped || model.inputHardwareClipped) : model.outputClipped
    }

    private var barColor: Color {
        if isClipped { return PluckTheme.danger }
        return db > -6.0 ? PluckTheme.warning : PluckTheme.live
    }

    var body: some View {
        let fraction = CGFloat(max(0.0, min(1.0, (db + 60.0) / 60.0)))
        HStack(spacing: 8) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(PluckTheme.control)
                    Capsule().fill(barColor).frame(width: geo.size.width * fraction)
                }
            }
            .frame(height: 6)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(isInput ? "Input Level" : "Output Level")
            .accessibilityValue(String(format: "%.1f dB", db))

            if isClipped {
                Button("Clip") {
                    if isInput { model.clearInputClip() } else { model.clearOutputClip() }
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(PluckTheme.danger)
                .help("The signal clipped. Click to clear.")
                .frame(width: 46, alignment: .trailing)
            } else {
                Text(db <= -59.9 ? "—" : String(format: "%.0f dB", db))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(PluckTheme.textMuted)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(width: 46, alignment: .trailing)
            }
        }
    }
}
