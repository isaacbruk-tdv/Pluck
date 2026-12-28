import SwiftUI

/// Colours shared by Pluck's own controls. Near-black, to sit next to the Helix editor, with one
/// accent (mint) that always means "signal is passing"; red means muted or clipped.
enum PluckTheme {
    static let background = Color(red: 0.055, green: 0.059, blue: 0.063)
    static let raised = Color(red: 0.102, green: 0.110, blue: 0.118)
    static let control = Color(red: 0.153, green: 0.165, blue: 0.176)
    static let line = Color.white.opacity(0.10)
    static let live = Color(red: 0.42, green: 0.86, blue: 0.71)
    static let onLive = Color(red: 0.02, green: 0.16, blue: 0.12)
    static let warning = Color(red: 0.96, green: 0.69, blue: 0.29)
    static let danger = Color(red: 0.95, green: 0.36, blue: 0.34)
    static let text = Color.white.opacity(0.92)
    static let textMuted = Color.white.opacity(0.58)
}

/// Small pill that lights up when its state is on.
struct PluckPillButton: View {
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
