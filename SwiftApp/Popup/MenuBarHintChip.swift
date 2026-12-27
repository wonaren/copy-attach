import AppKit
import SwiftUI

struct MenuBarHintChip: View {
    let help: String
    var isCompact = false
    let onRestore: () -> Void
    let onDismiss: () -> Void

    @Environment(\.appTheme) private var theme
    @State private var isHovering = false
    @State private var isHoveringDismiss = false

    private static let height: CGFloat = 24
    private static let cornerRadius: CGFloat = 6

    private var accent: Color { Color(nsColor: .controlAccentColor) }

    var body: some View {
        HStack(spacing: 5) {
            Button(action: onRestore) {
                HStack(spacing: 5) {
                    Image(systemName: "menubar.rectangle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(accent)
                    if !isCompact {
                        Text("恢复菜单栏")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(theme.popupPrimaryText)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(AppleTactileButtonStyle(scale: 0.94))
            .focusable(false)
            .help(help)
            .accessibilityLabel("重新显示菜单栏图标")

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundColor(isHoveringDismiss ? theme.popupPrimaryText : theme.popupMutedText)
                    .frame(width: 13, height: 13)
                    .background(
                        Circle()
                            .fill(isHoveringDismiss ? theme.popupRowHover : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(AppleTactileButtonStyle(scale: 0.88))
            .focusable(false)
            .onHover { hovering in
                isHoveringDismiss = hovering
            }
            .animation(ReduceMotion.animation(.easeOut(duration: 0.12)), value: isHoveringDismiss)
            .help("忽略此提示")
            .accessibilityLabel("忽略此提示")
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(height: Self.height)
        .background {
            let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
            shape
                .fill(accent.opacity(0.12))
                .overlay(
                    shape.fill(theme.popupRowHover.opacity(isHovering ? 1 : 0))
                )
        }
        .contentShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .onHover { hovering in
            isHovering = hovering
        }
        .animation(ReduceMotion.animation(.easeOut(duration: 0.14)), value: isHovering)
        .accessibilityElement(children: .contain)
    }
}
