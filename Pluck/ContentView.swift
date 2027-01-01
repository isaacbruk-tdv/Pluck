import SwiftUI
import AppKit

/// Pluck's main window: a collapsible sidebar of engine, routing and performance controls
/// next to the hosted plugin's editor.
struct ContentView: View {
    /// `UserDefaults` key for whether the sidebar is collapsed; shared with the View menu command.
    static let sidebarCollapsedKey = "pluck.isSidebarCollapsed"

    /// Width of the sidebar, including its padding.
    private static let sidebarWidth = SignalChainSidebar.width

    @ObservedObject var manager: AudioEngineManager
    var fullScreenController: LaunchFullScreenController? = nil
    var midiPanelController: MIDIPanelController? = nil

    /// Whether the sidebar is hidden, giving the plugin editor the window's full width.
    /// Persisted so it survives relaunch.
    @AppStorage(ContentView.sidebarCollapsedKey) private var isSidebarCollapsed = false

    var body: some View {
        HStack(spacing: 0) {
            if !isSidebarCollapsed {
                sidebar
                    .transition(.move(edge: .leading))

                Rectangle()
                    .fill(Color(NSColor.separatorColor))
                    .frame(width: 1)
                    .edgesIgnoringSafeArea(.all)
                    .transition(.move(edge: .leading))
            }

            workspace
        }
        .frame(minWidth: minWindowWidth, idealWidth: 1580, maxWidth: .infinity, minHeight: editorMinSize.height + AuxDock.barHeight, idealHeight: 760, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.2), value: isSidebarCollapsed)
        .preferredColorScheme(.dark)
        .modifier(AccentTint())
        .navigationTitle(manager.windowTitle)
        .modifier(TitleBarToolbar(
            isSidebarCollapsed: $isSidebarCollapsed,
            manager: manager,
            midiPanelController: midiPanelController
        ))
        .background(fullScreenAccessor)
        .onAppear {
            wirePluckMIDIActions()
            manager.activate()
            manager.auxSendModel.activate()
        }
    }

    private func setSidebarCollapsedWithoutAnimation(_ collapsed: Bool) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isSidebarCollapsed = collapsed
        }
    }

    private func wirePluckMIDIActions() {
        fullScreenController?.setSidebarCollapsedHandler = setSidebarCollapsedWithoutAnimation
        fullScreenController?.onFullScreenExited = {
            fullScreenController?.handleManualFullScreenExit(setSidebarCollapsed: setSidebarCollapsedWithoutAnimation)
        }
        manager.midiManager.onPluckAction = { action, intent in
            switch action {
            case .mute:
                switch intent {
                case .toggle:
                    manager.outputGainModel.toggleMute()
                case .setOn:
                    manager.outputGainModel.setMuted(true)
                case .setOff:
                    manager.outputGainModel.setMuted(false)
                case .none:
                    break
                }
            case .inputMute:
                switch intent {
                case .toggle:
                    manager.inputGainModel.toggleMute()
                case .setOn:
                    manager.inputGainModel.setMuted(true)
                case .setOff:
                    manager.inputGainModel.setMuted(false)
                case .none:
                    break
                }
            case .fullScreenHelix:
                guard let fullScreenController else { return }
                switch intent {
                case .toggle:
                    fullScreenController.toggleFullScreenHelix(
                        isSidebarCollapsed: isSidebarCollapsed,
                        setSidebarCollapsed: setSidebarCollapsedWithoutAnimation
                    )
                case .setOn:
                    fullScreenController.setFullScreenHelix(
                        true,
                        isSidebarCollapsed: isSidebarCollapsed,
                        setSidebarCollapsed: setSidebarCollapsedWithoutAnimation
                    )
                case .setOff:
                    fullScreenController.setFullScreenHelix(
                        false,
                        isSidebarCollapsed: isSidebarCollapsed,
                        setSidebarCollapsed: setSidebarCollapsedWithoutAnimation
                    )
                case .none:
                    break
                }
            case .toggleEngine:
                switch intent {
                case .toggle:
                    guard !manager.isBusy && manager.hasAnySupportedPlugin else { return }
                    if manager.isRunning {
                        manager.stopEngine()
                    } else {
                        manager.startEngine()
                    }
                case .setOn:
                    guard !manager.isBusy && manager.hasAnySupportedPlugin && !manager.isRunning else { return }
                    manager.startEngine()
                case .setOff:
                    guard manager.isRunning else { return }
                    manager.stopEngine()
                case .none:
                    break
                }
            case .bypassPlugin:
                switch intent {
                case .toggle:
                    manager.toggleBypass()
                case .setOn:
                    manager.isBypassed = true
                case .setOff:
                    manager.isBypassed = false
                case .none:
                    break
                }
            case .auxMute:
                switch intent {
                case .toggle:
                    manager.auxSendModel.toggleMute()
                case .setOn:
                    manager.auxSendModel.setMuted(true)
                case .setOff:
                    manager.auxSendModel.setMuted(false)
                case .none:
                    break
                }
            case .auxSendLevel:
                manager.auxSendModel.syncSendFromControl()
            case .auxView:
                let host = manager.auxEditorHost
                switch intent {
                case .toggle:
                    host.setExpanded(!host.isExpanded)
                case .setOn:
                    host.setExpanded(true)
                case .setOff:
                    host.setExpanded(false)
                case .none:
                    break
                }
            case .tapTempo:
                break // MIDIManager.onTapTempo carries the time of each tap.
            case .tuner:
                switch intent {
                case .toggle:
                    manager.tunerModel.toggle()
                case .setOn:
                    manager.tunerModel.setOpen(true)
                case .setOff:
                    manager.tunerModel.setOpen(false)
                case .none:
                    break
                }
            }
        }
    }

    @ViewBuilder
    private var fullScreenAccessor: some View {
        if let fullScreenController {
            WindowObserverAccessor(onWindowAttached: { window in
                fullScreenController.attachIfNeeded(to: window)
            })
            .frame(width: 0, height: 0)
        }
    }

    /// Smallest size of the plugin editor area for the current plugin. The window's minimum
    /// height is this height plus the aux bar; the sidebar scrolls when it doesn't fit.
    private var editorMinSize: CGSize {
        manager.hasAnySupportedPlugin ? manager.selectedPlugin.minimumEditorSize : SupportedPlugin.fallbackMinimumEditorSize
    }

    /// The window's minimum width: room for the plugin editor, plus the sidebar when it is shown.
    private var minWindowWidth: CGFloat {
        isSidebarCollapsed ? editorMinSize.width : editorMinSize.width + Self.sidebarWidth + 1
    }

    private var sidebar: some View {
        SignalChainSidebar(manager: manager)
    }

    /// Helix on top and the aux dock below it, in the same window.
    private var workspace: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                editor
                    .background(Color.black)
                AuxDock(
                    model: manager.auxSendModel,
                    host: manager.auxEditorHost,
                    availableHeight: geo.size.height
                )
            }
            .modifier(HiddenWhileTuning(tuner: manager.tunerModel))
            .overlay(TunerOverlay(tuner: manager.tunerModel, manager: manager))
        }
    }

    /// Helix may shrink below its usual minimum height while the aux shares the window.
    private var hostedEditorMinSize: CGSize {
        CGSize(width: editorMinSize.width, height: min(editorMinSize.height, AuxDock.minHelixHeight))
    }

    private var dockReserve: CGFloat {
        AuxDock.barHeight + (manager.auxEditorHost.isExpanded && manager.auxSendModel.selectedPlugin != nil ? 300 : 0)
    }

    /// The hosted plugin's editor, or a placeholder while it loads or when it is unavailable.
    private var editor: some View {
        VStack(spacing: 0) {
            if !manager.hasAnySupportedPlugin {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 48))
                        .foregroundColor(.orange)
                    Text("No Supported Line 6 Plugin Found")
                        .font(.title.weight(.bold))
                    Text("Pluck requires Line 6 Helix Native or Helix Stadium Native (Audio Unit) to function. Install either plugin and click Rescan Plugins.")
                        .font(.body)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                    Button("Rescan Plugins") {
                        manager.rescanPlugins()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let unit = manager.activeUnit {
                // Auto-fit sizes the window for the editor plus whatever sidebar is showing.
                AUViewRepresentable(
                    audioUnit: unit,
                    minimumEditorSize: hostedEditorMinSize,
                    sidebarWidth: isSidebarCollapsed ? 0 : Self.sidebarWidth + 1,
                    bottomReserve: dockReserve,
                    shouldSkipWindowResize: {
                        fullScreenController?.isFullScreenTransitionOrPending ?? false
                    }
                )
                    .id(ObjectIdentifier(unit))
            } else if case .error(let message) = manager.engineState {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 36))
                        .foregroundColor(.red)
                    Text("Audio Configuration Error")
                        .font(.headline)
                    Text(message)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 30)
                    HStack(spacing: 10) {
                        Button("Retry") {
                            manager.retryLoadingPlugin()
                        }
                        .buttonStyle(.borderedProminent)
                        ForEach(manager.availablePlugins.filter { $0 != manager.selectedPlugin }) { other in
                            Button("Open \(other.displayName)") {
                                manager.selectPlugin(other)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack {
                    ProgressView()
                        .scaleEffect(1.5)
                        .padding(.bottom, 10)
                    Text(manager.statusMessage)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // No minWidth or clipping here: the window's minimum width already keeps the editor at
        // least its plugin's minimum, and the editor host clips the plugin view itself. With
        // both modifiers, the title-bar part of the sidebar and divider stopped animating and
        // jumped into place after the sidebar slide.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(NSColor.underPageBackgroundColor))
    }
}

/// Puts the sidebar, engine, and output gain controls, the plugin switcher when both plugins
/// are installed, and the calm MIDI status pill in the window's title bar, without the Liquid
/// Glass capsule that macOS 26 and later draw behind toolbar items, so the buttons stay flat.
private struct TitleBarToolbar: ViewModifier {
    @Binding var isSidebarCollapsed: Bool
    @ObservedObject var manager: AudioEngineManager
    var midiPanelController: MIDIPanelController?

    func body(content: Content) -> some View {
        // Toolbar builders can't branch on availability before macOS 13, so branch here.
        if #available(macOS 26.0, *) {
            content.toolbar {
                ToolbarItemGroup(placement: .navigation) { buttons }
                    .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .principal) { pluginSwitcher }
                    .sharedBackgroundVisibility(.hidden)
                ToolbarItemGroup(placement: .primaryAction) { trailingItems }
                    .sharedBackgroundVisibility(.hidden)
            }
        } else {
            content.toolbar {
                ToolbarItemGroup(placement: .navigation) { buttons }
                ToolbarItem(placement: .principal) { pluginSwitcher }
                ToolbarItemGroup(placement: .primaryAction) { trailingItems }
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        SidebarToggleButton(isCollapsed: $isSidebarCollapsed)
        EngineToggleButton(manager: manager)
        InputGainButton(
            gainModel: manager.inputGainModel,
            meterModel: manager.meterModel,
            isEngineRunning: manager.isRunning,
            hasAcousticFeedbackRisk: manager.hasAcousticFeedbackRisk
        )
        OutputVolumeButton(
            gainModel: manager.outputGainModel,
            meterModel: manager.meterModel,
            isEngineRunning: manager.isRunning
        )
        TunerButton(tuner: manager.tunerModel)
    }

    // Toolbar builders can't branch before macOS 13, so the condition lives inside the item.
    @ViewBuilder private var pluginSwitcher: some View {
        if manager.canSwitchPlugins {
            PluginSwitcherButtons(manager: manager)
        }
    }

    @ViewBuilder private var trailingItems: some View {
        TempoButton(tempo: manager.tempoModel)
        midiPill
        cpuMeter
    }

    @ViewBuilder private var cpuMeter: some View {
        CPUMeterButton(model: manager.cpuMeterModel)
    }

    @ViewBuilder private var midiPill: some View {
        if let midiPanelController {
            TitleBarMIDIPill(
                midiManager: manager.midiManager,
                panelController: midiPanelController,
                isEngineRunning: manager.isRunning
            )
        }
    }
}
