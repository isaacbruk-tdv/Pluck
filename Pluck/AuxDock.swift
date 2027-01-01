import SwiftUI

/// The aux send, under the Helix editor: a bar with plugin, send, return and mute, and the
/// plugin's own editor below it.
struct AuxDock: View {
    static let barHeight: CGFloat = 46
    static let minEditorHeight: CGFloat = 120
    /// Helix always keeps at least this much height above the dock.
    static let minHelixHeight: CGFloat = 360

    @ObservedObject var model: AuxSendModel
    @ObservedObject var host: AuxEditorHost
    @ObservedObject var appearance = AppearanceModel.shared
    let availableHeight: CGFloat

    @AppStorage(AuxDock.heightKey) private var storedHeight: Double = 300
    @State private var dragStartHeight: CGFloat? = nil

    static let heightKey = "pluck.aux.dockHeight"

    static func showsEditor(model: AuxSendModel, host: AuxEditorHost) -> Bool {
        host.isExpanded && !host.isFloating && model.status == .ready
    }

    private var editorHeight: CGFloat {
        clampedHeight(CGFloat(storedHeight))
    }

    private func clampedHeight(_ height: CGFloat) -> CGFloat {
        let limit = min(host.editorSize.height, availableHeight - Self.barHeight - Self.minHelixHeight)
        return max(Self.minEditorHeight, min(height, max(Self.minEditorHeight, limit)))
    }

    var body: some View {
        VStack(spacing: 0) {
            if Self.showsEditor(model: model, host: host) {
                resizeHandle
            } else {
                Rectangle().fill(PluckTheme.line).frame(height: 1)
            }
            bar
            if Self.showsEditor(model: model, host: host) {
                AuxDockEditorSlot(host: host)
                    .frame(maxWidth: .infinity)
                    .frame(height: editorHeight)
                    .background(Color.black)
            }
        }
        .background(PluckTheme.background)
        .tint(PluckTheme.aux)
    }

    private var resizeHandle: some View {
        ZStack {
            Rectangle().fill(PluckTheme.line)
            Capsule().fill(PluckTheme.textMuted).frame(width: 36, height: 3)
        }
        .frame(height: 9)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let start = dragStartHeight ?? editorHeight
                    dragStartHeight = start
                    storedHeight = Double(clampedHeight(start - value.translation.height))
                }
                .onEnded { _ in dragStartHeight = nil }
        )
        .help("Drag to resize the aux")
    }

    private var bar: some View {
        HStack(spacing: 12) {
            if model.status == .ready {
                PluckIconButton(
                    systemImage: host.isExpanded ? "chevron.down" : "chevron.up",
                    help: host.isExpanded ? "Hide the aux plugin" : "Show the aux plugin"
                ) {
                    host.setExpanded(!host.isExpanded)
                }
            }

            pluginMenu

            switch model.status {
            case .ready:
                Picker("", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                    ForEach(AuxMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help(model.mode.helpText)
                .accessibilityLabel("Aux Routing")
                Spacer(minLength: 8)
                if model.mode == .send {
                    AuxLevelSlider(
                        title: "Send",
                        db: model.sendDB,
                        isDimmed: model.isMuted,
                        onChange: { model.setSendDB($0, persist: false) },
                        onReset: { model.setSendDB(OutputGain.unityDB) },
                        onCommit: { model.persistLevels() }
                    )
                }
                AuxLevelSlider(
                    title: model.mode == .series ? "Level" : "Return",
                    db: model.returnDB,
                    isDimmed: false,
                    onChange: { model.setReturnDB($0, persist: false) },
                    onReset: { model.setReturnDB(OutputGain.unityDB) },
                    onCommit: { model.persistLevels() }
                )
                PluckPillButton(
                    title: "Mute",
                    isOn: model.isMuted,
                    help: "Take the plugin out; its tail rings out and the guitar keeps playing"
                ) {
                    model.toggleMute()
                }
                PluckIconButton(
                    systemImage: host.isFloating ? "rectangle.bottomthird.inset.filled" : "macwindow",
                    help: host.isFloating ? "Put the plugin back under Helix" : "Open the plugin in its own window"
                ) {
                    host.setFloating(!host.isFloating, title: model.selectedPlugin?.name ?? "Aux")
                }
            case .loading:
                ProgressView().controlSize(.small)
                Text("Loading…").font(.system(size: 12)).foregroundColor(PluckTheme.textMuted)
                Spacer()
            case .failed(let message):
                Text(message)
                    .font(.system(size: 12))
                    .foregroundColor(PluckTheme.warning)
                    .lineLimit(1)
                    .help(message)
                Button("Try again") { model.retry() }.controlSize(.small)
                Spacer()
            case .empty:
                Text("Add a reverb or delay after Helix.")
                    .font(.system(size: 12))
                    .foregroundColor(PluckTheme.textMuted)
                    .lineLimit(1)
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: Self.barHeight)
    }

    private var pluginMenu: some View {
        Menu {
            ForEach(vendors, id: \.self) { vendor in
                Menu(vendor.isEmpty ? "Other" : vendor) {
                    ForEach(model.availablePlugins.filter { $0.vendor == vendor }) { plugin in
                        Button(plugin.name) { model.select(plugin) }
                    }
                }
            }
            Divider()
            Menu("MIDI Channel") {
                Button(model.midiChannel == nil ? "✓ None" : "None") { model.setMIDIChannel(nil) }
                ForEach(1...16, id: \.self) { channel in
                    Button(model.midiChannel == channel ? "✓ Channel \(channel)" : "Channel \(channel)") {
                        model.setMIDIChannel(channel)
                    }
                }
            }
            Button("Rescan Plugins") { model.rescan() }
            if model.selectedPlugin != nil {
                Button("Remove Plugin") { model.remove() }
            }
        } label: {
            Text(model.selectedPlugin?.name ?? "Add aux plugin")
                .font(.system(size: 13, weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(model.status == .loading)
        .accessibilityLabel("Aux Plugin")
    }

    private var vendors: [String] {
        var seen = Set<String>()
        return model.availablePlugins.map(\.vendor).filter { seen.insert($0).inserted }
    }
}

/// One labelled level with its value. Double-click or Option-click resets it to 0 dB.
private struct AuxLevelSlider: View {
    let title: String
    let db: Float
    let isDimmed: Bool
    let onChange: (Float) -> Void
    let onReset: () -> Void
    let onCommit: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(PluckTheme.textMuted)
            ResettableGainSlider(
                value: Binding(
                    get: { OutputGain.sliderPosition(for: db) },
                    set: { onChange(OutputGain.db(fromSliderPosition: $0)) }
                ),
                accessibilityLabel: "Aux \(title)",
                accessibilityValue: OutputGain.formattedDB(db),
                onReset: onReset,
                onCommit: onCommit,
                trackColor: PluckTheme.aux
            )
            .frame(minWidth: 50, idealWidth: 110, maxWidth: 140)
            Text(OutputGain.formattedDB(db))
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(isDimmed ? PluckTheme.danger : PluckTheme.text)
                .frame(width: 58, alignment: .trailing)
        }
    }
}
