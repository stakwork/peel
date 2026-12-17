import PeelCore
import SwiftUI

/// Circular countdown ring shared by the iOS and Mac Authenticator views.
/// Displays remaining whole seconds inside a progress ring that switches to
/// `Theme.attention` in the final 5 seconds before code rotation.
struct CountdownRing: View {
    let date: Date
    let period: Int
    var size: CGFloat = 32

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var remaining: Int {
        TOTPGenerator.remainingSeconds(at: date, period: period)
    }

    private var fraction: Double {
        TOTPGenerator.progress(at: date, period: period)
    }

    private var expiringSoon: Bool {
        remaining <= 5
    }

    private var tint: Color {
        expiringSoon ? Theme.attention : Theme.accent
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Theme.divider, lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .linear(duration: 0.25), value: remaining)
            Text("\(remaining)")
                .font(.system(size: max(10, size * 0.34), weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(expiringSoon ? Theme.attention : Theme.secondaryText)
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "\(remaining) seconds remaining", table: "Shared"))
    }
}
