import AppKit
import SwiftUI

final class ReduceMotionState: @unchecked Sendable {
    static let shared = ReduceMotionState()

    private static let cacheLifetime: CFAbsoluteTime = 0.25

    private let lock = NSLock()

    private var isOn: Bool = ReduceMotionState.readPreference()

    private var lastRead: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    private init() {}

    static let manualKey = "ManualReduceMotion"

    static func readPreference() -> Bool {
        UserDefaults.standard.bool(forKey: manualKey)
            || CFPreferencesCopyAppValue("reduceMotion" as CFString,
                                         "com.apple.universalaccess" as CFString) as? Bool ?? false
    }

    func current() -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        guard now - lastRead > Self.cacheLifetime else { return isOn }
        lastRead = now
        isOn = ReduceMotionState.readPreference()
        return isOn
    }
}

enum ReduceMotion {
    static var isOn: Bool {
        ReduceMotionState.shared.current()
    }

    static func duration(_ value: TimeInterval) -> TimeInterval {
        isOn ? 0 : value
    }

    static func animation(_ animation: Animation) -> Animation? {
        isOn ? nil : animation
    }

    static func transition(_ transition: AnyTransition) -> AnyTransition {
        isOn ? .opacity : transition
    }

    static func scale(_ value: CGFloat) -> CGFloat {
        isOn ? 1 : value
    }

    static func blur(_ value: CGFloat) -> CGFloat {
        isOn ? 0 : value
    }
}

enum MotionSymbol {
    case bounce(Bool)
    case pulse(isActive: Bool = true)
}

extension View {
    @ViewBuilder
    func reduceMotionSymbol(_ effect: MotionSymbol) -> some View {
        if #available(macOS 14.0, *), !ReduceMotion.isOn {
            switch effect {
            case .bounce(let value): symbolEffect(.bounce, value: value)
            case .pulse(let active): symbolEffect(.pulse, isActive: active)
            }
        } else {
            self
        }
    }
}

enum AppleMotion {
    static var snappy: Animation? {
        ReduceMotion.isOn ? nil : .spring(response: 0.22, dampingFraction: 0.78, blendDuration: 0)
    }

    static var smooth: Animation? {
        ReduceMotion.isOn ? nil : .spring(response: 0.30, dampingFraction: 0.82, blendDuration: 0)
    }

    static var tactilePress: Animation? {
        ReduceMotion.isOn ? nil : .spring(response: 0.16, dampingFraction: 0.70, blendDuration: 0)
    }
}

extension AnyTransition {
    static var appleScaleFade: AnyTransition {
        if ReduceMotion.isOn { return .opacity }
        return .asymmetric(
            insertion: .scale(scale: 0.992).combined(with: .opacity),
            removal: .scale(scale: 0.992).combined(with: .opacity)
        )
    }
}

struct AppleTactileButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? ReduceMotion.scale(scale) : 1.0)
            .animation(AppleMotion.tactilePress, value: configuration.isPressed)
    }
}

struct LinearShimmerModifier: ViewModifier {
    @State private var isAnimating = false
    var isActive: Bool = true
    var duration: Double = 1.35

    private var active: Bool { isActive && !ReduceMotion.isOn }

    func body(content: Content) -> some View {
        content
            .overlay {
                if active {
                    GeometryReader { geo in
                        let width = max(geo.size.width, 1)
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(0.0), location: 0.0),
                                .init(color: Color.white.opacity(0.20), location: 0.5),
                                .init(color: Color.white.opacity(0.0), location: 1.0)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: max(width * 0.75, 50))
                        .offset(x: isAnimating ? width + 60 : -width * 0.75 - 60)
                        .blendMode(.plusLighter)
                    }
                    .mask(content)
                    .allowsHitTesting(false)
                    .onAppear {
                        withAnimation(.linear(duration: duration).repeatForever(autoreverses: false)) {
                            isAnimating = true
                        }
                    }
                }
            }
    }
}

extension View {
    func linearShimmer(isActive: Bool = true, duration: Double = 1.35) -> some View {
        modifier(LinearShimmerModifier(isActive: isActive, duration: duration))
    }
}

struct ShimmerPlaceholderCard: View {
    let title: String
    let iconName: String
    var maxHeight: CGFloat = 100

    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @State private var iconPulses = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(theme.popupRowHover.opacity(colorScheme == .dark ? 0.35 : 0.60))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(theme.popupRowBorder, lineWidth: 0.8)
                )

            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.system(size: 15))
                    .foregroundColor(theme.popupSecondaryText)
                    .opacity(iconPulses ? 0.45 : 1.0)
                    .animation(ReduceMotion.isOn ? nil : .easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: iconPulses)
                    .onAppear {
                        if !ReduceMotion.isOn { iconPulses = true }
                    }

                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(theme.popupSecondaryText)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .frame(maxHeight: maxHeight)
        .frame(maxWidth: .infinity)
        .linearShimmer(isActive: true, duration: 1.35)
    }
}

struct AppleToastCard: View {
    let message: String
    let iconName: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: iconName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Color(nsColor: .systemGreen))
            Text(message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(colorScheme == .dark ? .white : Color(white: 0.1))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background {
            Capsule(style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.18 : 0.40), lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 3)
        }
    }
}
