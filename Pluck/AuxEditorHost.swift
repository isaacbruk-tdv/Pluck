import AppKit
import AVFoundation
import CoreAudioKit
import SwiftUI

/// Holds the aux plugin's own view at its natural size. Flipped, so a plugin that resizes
/// itself stays anchored to the top left.
@MainActor
private final class AuxEditorContainerView: NSView {
    override var isFlipped: Bool { true }
}

/// Centres the editor when the dock is larger than the plugin.
@MainActor
private final class AuxCenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let documentView else { return rect }
        if documentView.frame.width < rect.width {
            rect.origin.x = (documentView.frame.width - rect.width) / 2
        }
        if documentView.frame.height < rect.height {
            rect.origin.y = (documentView.frame.height - rect.height) / 2
        }
        return rect
    }
}

/// Owns the aux plugin's editor and places it either in the dock under Helix or in a floating panel.
/// There is only ever one editor view; it moves between the two.
@MainActor
final class AuxEditorHost: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var isExpanded: Bool
    @Published private(set) var isFloating = false
    @Published private(set) var editorSize = NSSize(width: 640, height: 320)

    private static let expandedKey = "pluck.aux.dockExpanded"

    private let userDefaults: UserDefaults
    private let container = AuxEditorContainerView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
    private var editor: NSViewController?
    private var loadedUnitID: ObjectIdentifier?
    private var frameObserver: NotificationObserverToken?
    private var panel: NSPanel?
    private weak var dockScrollView: NSScrollView?

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.isExpanded = userDefaults.object(forKey: Self.expandedKey) as? Bool ?? true
        super.init()
    }

    func setExpanded(_ expanded: Bool) {
        guard expanded != isExpanded else { return }
        isExpanded = expanded
        userDefaults.set(expanded, forKey: Self.expandedKey)
    }

    /// Loads the editor for `unit`, or clears it for `nil`.
    func setUnit(_ unit: AVAudioUnit?) {
        let unitID = unit.map { ObjectIdentifier($0) }
        guard unitID != loadedUnitID else { return }
        clearEditor()
        loadedUnitID = unitID
        guard let unit else {
            setFloating(false, title: "")
            return
        }
        unit.auAudioUnit.requestViewController { vc in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loadedUnitID == unitID else { return }
                self.install(vc)
            }
        }
    }

    func setFloating(_ floating: Bool, title: String) {
        guard floating != isFloating else { return }
        isFloating = floating
        if floating {
            showPanel(title: title)
        } else {
            panel?.delegate = nil
            panel?.orderOut(nil)
            panel?.contentView = nil
            panel = nil
            attachToDock()
        }
    }

    /// Called by the dock's scroll view when it appears.
    func dockDidAppear(_ scrollView: NSScrollView) {
        dockScrollView = scrollView
        attachToDock()
    }

    func windowWillClose(_ notification: Notification) {
        // Closing the panel puts the editor back in the dock.
        DispatchQueue.main.async { [weak self] in
            self?.setFloating(false, title: "")
        }
    }

    // MARK: - Private

    private func attachToDock() {
        guard !isFloating, let dockScrollView, dockScrollView.documentView !== container else { return }
        container.removeFromSuperview()
        dockScrollView.documentView = container
    }

    private func clearEditor() {
        frameObserver = nil
        for subview in container.subviews {
            subview.removeFromSuperview()
        }
        editor = nil
    }

    private func install(_ viewController: NSViewController?) {
        clearEditor()
        guard let viewController else {
            let label = NSTextField(labelWithString: "This plugin has no editor.")
            label.textColor = .secondaryLabelColor
            resizeContainer(to: NSSize(width: 360, height: 120))
            label.sizeToFit()
            label.setFrameOrigin(NSPoint(x: (360 - label.frame.width) / 2, y: 52))
            container.addSubview(label)
            return
        }
        let view = viewController.view
        let preferred = viewController.preferredContentSize
        var size = view.frame.size
        if size.width < 1 || size.height < 1 { size = preferred }
        if size.width < 1 || size.height < 1 { size = NSSize(width: 640, height: 400) }
        view.frame = NSRect(origin: .zero, size: size)
        editor = viewController
        resizeContainer(to: size)
        container.addSubview(view)
        followSize(of: view)
    }

    private func resizeContainer(to size: NSSize) {
        container.setFrameSize(size)
        if editorSize != size { editorSize = size }
        if let panel {
            let topLeft = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
            panel.setContentSize(size)
            panel.setFrameTopLeftPoint(topLeft)
        }
    }

    /// Plugins with their own size menu resize their view, so keep the container fitted to it.
    private func followSize(of view: NSView) {
        view.postsFrameChangedNotifications = true
        frameObserver = NotificationObserverToken(NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: view,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let size = self.editor?.view.frame.size,
                      size.width > 1, size.height > 1, size != self.container.frame.size else { return }
                self.resizeContainer(to: size)
            }
        })
    }

    private func showPanel(title: String) {
        dockScrollView?.documentView = nil
        // The panel stretches its content view, so the container keeps its size inside a wrapper.
        let wrapper = AuxEditorContainerView(frame: container.frame)
        container.setFrameOrigin(.zero)
        wrapper.addSubview(container)

        let newPanel = NSPanel(
            contentRect: wrapper.frame,
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        newPanel.title = title
        newPanel.isFloatingPanel = true
        newPanel.hidesOnDeactivate = true
        newPanel.isReleasedWhenClosed = false
        newPanel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        newPanel.appearance = NSAppearance(named: .darkAqua)
        newPanel.contentView = wrapper
        newPanel.setContentSize(container.frame.size)
        newPanel.delegate = self
        newPanel.center()
        panel = newPanel
        newPanel.makeKeyAndOrderFront(nil)
    }
}

/// Scrollable slot in the dock where `AuxEditorHost` puts the plugin's view.
struct AuxDockEditorSlot: NSViewRepresentable {
    let host: AuxEditorHost

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        scrollView.contentView = AuxCenteringClipView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.borderType = .noBorder
        host.dockDidAppear(scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {}
}
