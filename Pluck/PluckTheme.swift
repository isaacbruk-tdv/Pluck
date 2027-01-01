import SwiftUI

/// Colours shared by Pluck's own controls. The user picks the accent, Helix, aux and background in
/// Appearance; red always means muted or clipped. Views that use them observe `AppearanceModel`.
enum PluckTheme {
    static let line = Color.white.opacity(0.10)
    static let warning = Color(red: 0.96, green: 0.69, blue: 0.29)
    /// Fixed, so that in tune is green whatever accent the user picks.
    static let inTune = Color(red: 0.30, green: 0.85, blue: 0.39)
    static let danger = Color(red: 0.95, green: 0.36, blue: 0.34)
    static let text = Color.white.opacity(0.92)
    static let textMuted = Color.white.opacity(0.58)

    @MainActor private static func chosen(_ slot: ThemeSlot) -> ThemeColor { AppearanceModel.shared.color(slot) }

    @MainActor static var background: Color { chosen(.background).color }
    @MainActor static var raised: Color { chosen(.background).lightened(by: 0.05).color }
    @MainActor static var control: Color { chosen(.background).lightened(by: 0.105).color }
    @MainActor static var live: Color { chosen(.accent).color }
    @MainActor static var helix: Color { chosen(.helix).color }
    @MainActor static var aux: Color { chosen(.aux).color }
    /// Text on top of the accent: dark on light colours, white on dark ones.
    @MainActor static var onLive: Color {
        chosen(.accent).luminance > 0.4 ? Color.black.opacity(0.85) : Color.white
    }
}

/// Small pill that lights up when its state is on.
struct PluckPillButton: View {
    @ObservedObject var appearance = AppearanceModel.shared
    let title: String
    let isOn: Bool
    var onColor: Color = PluckTheme.danger
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(isOn ? .black.opacity(0.85) : PluckTheme.textMuted)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(isOn ? onColor : PluckTheme.control))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

/// Icon-only button with a hover-sized hit area.
struct PluckIconButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(PluckTheme.textMuted)
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}
