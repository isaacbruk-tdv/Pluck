import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A colour stored as plain sRGB numbers, so it can be saved as "#RRGGBB" and compared.
struct ThemeColor: Equatable, Sendable {
    var red: Double
    var green: Double
    var blue: Double

    init(red: Double, green: Double, blue: Double) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
    }

    init?(hex: String) {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, digits.allSatisfy({ $0.isHexDigit }), let value = UInt32(digits, radix: 16) else {
            return nil
        }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    init?(_ color: Color) {
        guard let converted = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        self.init(
            red: Double(converted.redComponent),
            green: Double(converted.greenComponent),
            blue: Double(converted.blueComponent)
        )
    }

    var hex: String {
        String(
            format: "#%02X%02X%02X",
            Int((red * 255).rounded()), Int((green * 255).rounded()), Int((blue * 255).rounded())
        )
    }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }

    /// Perceived brightness, 0 (black) to 1 (white).
    var luminance: Double { 0.2126 * red + 0.7152 * green + 0.0722 * blue }

    /// Mixes in `amount` of white, for panels and controls that sit above the background.
    func lightened(by amount: Double) -> ThemeColor {
        ThemeColor(
            red: red + (1 - red) * amount,
            green: green + (1 - green) * amount,
            blue: blue + (1 - blue) * amount
        )
    }

    /// Darkens the colour until the white text on top of it stays readable on stage.
    func darkened(toLuminance limit: Double) -> ThemeColor {
        guard luminance > limit, luminance > 0 else { return self }
        let scale = limit / luminance
        return ThemeColor(red: red * scale, green: green * scale, blue: blue * scale)
    }
}

/// The colours the user can choose. Red stays reserved for muted and clipped.
enum ThemeSlot: String, CaseIterable, Identifiable, Sendable {
    case accent, helix, aux, background

    var id: String { rawValue }

    var title: String {
        switch self {
        case .accent: return "Accent"
        case .helix: return "Helix"
        case .aux: return "Aux plugin"
        case .background: return "Background"
        }
    }

    var detail: String {
        switch self {
        case .accent: return "Start, signal lines and level meters"
        case .helix: return "Helix in the signal chain"
        case .aux: return "BigSky or any other aux plugin"
        case .background: return "Kept dark so the text stays readable"
        }
    }

    var defaultColor: ThemeColor {
        switch self {
        case .accent: return ThemeColor(red: 0.42, green: 0.86, blue: 0.71)
        case .helix: return ThemeColor(red: 0.96, green: 0.72, blue: 0.36)
        case .aux: return ThemeColor(red: 0.36, green: 0.69, blue: 0.96)
        case .background: return ThemeColor(red: 0.055, green: 0.059, blue: 0.063)
        }
    }

    var defaultsKey: String { "pluck.appearance.\(rawValue)" }

    func adjusted(_ color: ThemeColor) -> ThemeColor {
        self == .background ? color.darkened(toLuminance: 0.16) : color
    }
}

/// The user's colours and logo. Views observe it, so a change shows while picking.
@MainActor
final class AppearanceModel: ObservableObject {
    static let shared = AppearanceModel(
        userDefaults: .standard,
        directoryURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Pluck Aux", isDirectory: true)
    )

    @Published private(set) var colors: [ThemeSlot: ThemeColor]
    /// The user's own logo, or `nil` for Pluck's.
    @Published private(set) var customLogo: NSImage?
    @Published private(set) var logoError: String?

    private let userDefaults: UserDefaults
    private let directoryURL: URL?

    private var logoURL: URL? { directoryURL?.appendingPathComponent("SidebarLogo.png") }

    init(userDefaults: UserDefaults, directoryURL: URL?) {
        self.userDefaults = userDefaults
        self.directoryURL = directoryURL
        var loaded: [ThemeSlot: ThemeColor] = [:]
        for slot in ThemeSlot.allCases {
            let saved = userDefaults.string(forKey: slot.defaultsKey).flatMap(ThemeColor.init(hex:))
            loaded[slot] = saved.map(slot.adjusted) ?? slot.defaultColor
        }
        colors = loaded
        customLogo = directoryURL.flatMap {
            NSImage(contentsOf: $0.appendingPathComponent("SidebarLogo.png"))
        }
    }

    func color(_ slot: ThemeSlot) -> ThemeColor { colors[slot] ?? slot.defaultColor }

    func setColor(_ color: ThemeColor, for slot: ThemeSlot) {
        let adjusted = slot.adjusted(color)
        guard adjusted != self.color(slot) else { return }
        colors[slot] = adjusted
        userDefaults.set(adjusted.hex, forKey: slot.defaultsKey)
    }

    func resetColors() {
        for slot in ThemeSlot.allCases {
            userDefaults.removeObject(forKey: slot.defaultsKey)
            colors[slot] = slot.defaultColor
        }
    }

    func chooseLogo() {
        let panel = NSOpenPanel()
        panel.title = "Choose a logo"
        panel.allowedContentTypes = [.image, .pdf]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setLogo(from: url)
    }

    /// Keeps a copy, so the logo survives the original being moved or deleted.
    func setLogo(from url: URL) {
        guard let source = NSImage(contentsOf: url), let png = Self.pngData(from: source) else {
            logoError = "Pluck couldn't read that image. Try a PNG or JPG."
            return
        }
        guard let directoryURL, let logoURL else { return }
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try png.write(to: logoURL, options: .atomic)
            customLogo = NSImage(data: png)
            logoError = nil
        } catch {
            logoError = "Pluck couldn't save the logo: \(error.localizedDescription)"
        }
    }

    func removeLogo() {
        if let logoURL, FileManager.default.fileExists(atPath: logoURL.path) {
            do {
                try FileManager.default.removeItem(at: logoURL)
            } catch {
                logoError = "Pluck couldn't remove the logo: \(error.localizedDescription)"
                return
            }
        }
        customLogo = nil
        logoError = nil
    }

    /// PNG with transparency, its longest side at 512 pixels.
    private static func pngData(from image: NSImage) -> Data? {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return nil }
        let scale = 512 / longest
        let width = max(1, Int((image.size.width * scale).rounded()))
        let height = max(1, Int((image.size.height * scale).rounded()))
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])
    }
}

/// Applies the accent to everything inside without redrawing the hosted plugin editors.
struct AccentTint: ViewModifier {
    @ObservedObject var appearance = AppearanceModel.shared

    func body(content: Content) -> some View {
        content.tint(appearance.color(.accent).color)
    }
}

/// The user's logo, or Pluck's icon.
struct SidebarLogo: View {
    @ObservedObject var appearance = AppearanceModel.shared
    let maxHeight: CGFloat

    var body: some View {
        Image(nsImage: appearance.customLogo ?? NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(maxWidth: 180, maxHeight: maxHeight)
            .accessibilityLabel(appearance.customLogo == nil ? "Pluck logo" : "Your logo")
    }
}

/// Floating window with the colours and the logo. A window and not a popover, because a popover
/// would close as soon as the system colour picker opens.
@MainActor
final class AppearancePanelController {
    static let shared = AppearancePanelController()

    private var panel: NSPanel?

    private init() {}

    func show() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 420),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "Appearance"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.appearance = NSAppearance(named: .darkAqua)
        let hosting = NSHostingView(rootView: AppearancePanelView())
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
        panel.center()
        return panel
    }
}

private struct AppearancePanelView: View {
    @ObservedObject var appearance = AppearanceModel.shared

    private func binding(for slot: ThemeSlot) -> Binding<Color> {
        Binding(
            get: { appearance.color(slot).color },
            set: { newValue in
                if let color = ThemeColor(newValue) { appearance.setColor(color, for: slot) }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(ThemeSlot.allCases) { slot in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(slot.title).font(.system(size: 13, weight: .semibold))
                        Text(slot.detail).font(.system(size: 11)).foregroundColor(.secondary)
                    }
                    Spacer()
                    ColorPicker(slot.title, selection: binding(for: slot), supportsOpacity: false)
                        .labelsHidden()
                }
            }
            Button("Reset Colors") { appearance.resetColors() }

            Divider()

            Text("Logo").font(.system(size: 13, weight: .semibold))
            SidebarLogo(maxHeight: 72)
                .frame(maxWidth: .infinity)
                .frame(height: 72)
            HStack {
                Button("Choose Image…") { appearance.chooseLogo() }
                Button("Use Pluck Logo") { appearance.removeLogo() }
                    .disabled(appearance.customLogo == nil)
            }
            Text(appearance.logoError ?? "A PNG with a transparent background looks best.")
                .font(.system(size: 11))
                .foregroundColor(appearance.logoError == nil ? .secondary : PluckTheme.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 320)
    }
}
