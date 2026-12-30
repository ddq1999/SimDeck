import SwiftUI
import UIKit

/// Unified Bézier & spring motion tokens shared across SimDeck iOS/iPadOS (aligned with Web Console).
enum SimDeckMotion {
    /// Fast launch, long smooth deceleration (NumberFlow, progress fills, panel reveals).
    static let outExpo = Animation.timingCurve(0.16, 1.0, 0.3, 1.0, duration: 0.38)
    /// Crisp overshoot spring (switches, copy-to-checkmark morph, badge pops).
    static let spring = Animation.spring(response: 0.32, dampingFraction: 0.68)
    /// Restrained spring (sliding tab capsules, grid reflow, expanding cards).
    static let springSoft = Animation.spring(response: 0.36, dampingFraction: 0.80)
    /// Immediate tactile feedback (button press / release).
    static let press = Animation.timingCurve(0.2, 0.0, 0.0, 1.0, duration: 0.14)
}

/// Consistent semantic tactile feedback across all native interactions.
@MainActor
enum SimDeckHaptics {
    static func light() {
        let g = UIImpactFeedbackGenerator(style: .light)
        g.prepare()
        g.impactOccurred()
    }

    static func medium() {
        let g = UIImpactFeedbackGenerator(style: .medium)
        g.prepare()
        g.impactOccurred()
    }

    static func selection() {
        let g = UISelectionFeedbackGenerator()
        g.prepare()
        g.selectionChanged()
    }

    static func success() {
        let g = UINotificationFeedbackGenerator()
        g.prepare()
        g.notificationOccurred(.success)
    }

    static func warning() {
        let g = UINotificationFeedbackGenerator()
        g.prepare()
        g.notificationOccurred(.warning)
    }

    static func error() {
        let g = UINotificationFeedbackGenerator()
        g.prepare()
        g.notificationOccurred(.error)
    }
}

struct SimDeckCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 18
    var borderColor: Color? = nil
    var borderWidth: CGFloat = 0.75

    func body(content: Content) -> some View {
        let resolvedBorder: Color = {
            if let borderColor { return borderColor }
            return colorScheme == .dark ? Color.white.opacity(0.08) : Color.primary.opacity(0.06)
        }()
        content
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(resolvedBorder, lineWidth: borderWidth)
            )
            .shadow(color: colorScheme == .dark ? .clear : Color.black.opacity(0.04), radius: 10, x: 0, y: 3)
    }
}

/// Liquid Glass inspired floating surface: ultra-thin translucent material + specular rim gradient.
struct SimDeckGlassModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 20

    func body(content: Content) -> some View {
        let rimGradient = LinearGradient(
            colors: colorScheme == .dark
                ? [Color.white.opacity(0.24), Color.white.opacity(0.05), Color.white.opacity(0.12)]
                : [Color.white.opacity(0.92), Color.white.opacity(0.32), Color.black.opacity(0.07)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        content
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(rimGradient, lineWidth: 1)
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.12),
                radius: 14,
                x: 0,
                y: 6
            )
    }
}

/// Subtle Magic UI shimmer sweep for progress bars and active indicators.
struct SimDeckShimmerModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var active: Bool = true
    @State private var phase: CGFloat = -0.85

    func body(content: Content) -> some View {
        let shouldRun = active && !reduceMotion
        content
            .overlay {
                if shouldRun {
                    GeometryReader { geo in
                        let w = max(geo.size.width, 40)
                        LinearGradient(
                            colors: [.clear, Color.white.opacity(0.38), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: w * 0.55)
                        .offset(x: phase * w)
                    }
                    .allowsHitTesting(false)
                    .clipped()
                }
            }
            .task(id: shouldRun) {
                phase = -0.85
                guard shouldRun else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 2.2).repeatForever(autoreverses: false)) {
                    phase = 1.4
                }
            }
            .onDisappear {
                phase = -0.85
            }
    }
}

/// Native iOS 17 NumberFlow rolling numeric transition respecting Reduce Motion.
struct SimDeckNumericFlowModifier<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: V

    func body(content: Content) -> some View {
        content
            .monospacedDigit()
            .contentTransition(.numericText())
            .animation(reduceMotion ? nil : SimDeckMotion.outExpo, value: value)
    }
}

/// Expanding sonar pulse ring for active handshake steps and live status indicators.
struct SimDeckSonarRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let color: Color
    var size: CGFloat = 18
    @State private var pulsing = false

    var body: some View {
        Circle()
            .stroke(color.opacity(pulsing ? 0.0 : 0.55), lineWidth: 2)
            .frame(width: size, height: size)
            .scaleEffect(pulsing ? 1.65 : 0.92)
            .task(id: reduceMotion) {
                pulsing = false
                guard !reduceMotion else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(.timingCurve(0.16, 1.0, 0.3, 1.0, duration: 1.5).repeatForever(autoreverses: false)) {
                    pulsing = true
                }
            }
            .onDisappear {
                pulsing = false
            }
            .allowsHitTesting(false)
    }
}

extension View {
    func simDeckCard(
        cornerRadius: CGFloat = 18,
        borderColor: Color? = nil,
        borderWidth: CGFloat = 0.75
    ) -> some View {
        modifier(SimDeckCardModifier(cornerRadius: cornerRadius, borderColor: borderColor, borderWidth: borderWidth))
    }

    func simDeckGlass(cornerRadius: CGFloat = 20) -> some View {
        modifier(SimDeckGlassModifier(cornerRadius: cornerRadius))
    }

    func simDeckShimmer(active: Bool = true) -> some View {
        modifier(SimDeckShimmerModifier(active: active))
    }

    func simDeckNumericFlow<V: Equatable>(value: V) -> some View {
        modifier(SimDeckNumericFlowModifier(value: value))
    }
}

struct SimDeckPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var scale: CGFloat = 0.94

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1.0)
            .opacity(configuration.isPressed ? 0.86 : 1.0)
            .animation(reduceMotion ? nil : SimDeckMotion.spring, value: configuration.isPressed)
    }
}

/// Magic UI / Animate UI inspired copy button that morphs from copy icon to green checkmark in-place.
struct SimDeckCopyButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let textToCopy: String
    var label: String? = nil
    var copiedLabel: String = "已复制"
    var onCopied: (() -> Void)? = nil

    @State private var isCopied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            UIPasteboard.general.string = textToCopy
            SimDeckHaptics.light()
            withAnimation(reduceMotion ? nil : SimDeckMotion.spring) {
                isCopied = true
            }
            onCopied?()
            resetTask?.cancel()
            resetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : SimDeckMotion.springSoft) {
                    isCopied = false
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.caption.weight(.semibold))
                    .contentTransition(.symbolEffect(.replace))
                if let label {
                    Text(isCopied ? copiedLabel : label)
                        .font(.caption.weight(.medium))
                }
            }
            .foregroundStyle(isCopied ? Color.green : Color.accentColor)
            .padding(.horizontal, label != nil ? 9 : 6)
            .padding(.vertical, 4)
            .background(
                (isCopied ? Color.green.opacity(0.14) : Color(.tertiarySystemFill)),
                in: Capsule()
            )
        }
        .buttonStyle(SimDeckPressButtonStyle(scale: 0.93))
        .accessibilityLabel(isCopied ? copiedLabel : (label ?? "复制"))
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
            isCopied = false
        }
    }
}

struct SimDeckIconBadge: View {
    let systemImage: String
    var colors: [Color] = [.blue, .indigo]
    var size: CGFloat = 44

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(
                LinearGradient(
                    colors: colors,
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: systemImage)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(.white)
            )
            .shadow(color: (colors.first ?? .blue).opacity(0.22), radius: 5, x: 0, y: 2)
    }
}

struct SimDeckStatusPill: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    let color: Color
    var showDot: Bool = true
    var isPulsing: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            if showDot {
                ZStack {
                    if isPulsing {
                        SimDeckSonarRing(color: color, size: 7)
                    }
                    Circle()
                        .fill(color)
                        .frame(width: 6, height: 6)
                }
                .frame(width: 8, height: 8)
            }
            Text(title)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.12))
        .clipShape(Capsule())
        .animation(reduceMotion ? nil : SimDeckMotion.outExpo, value: title)
    }
}

/// Centers content cleanly on wide iPad screens while staying edge-to-edge on iPhone and narrow Split View.
struct SimDeckAdaptiveContainer<Content: View>: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    var maxWidth: CGFloat = 960
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(maxWidth: sizeClass == .regular ? maxWidth : .infinity, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, sizeClass == .regular ? 20 : 14)
            .padding(.vertical, 12)
    }
}
