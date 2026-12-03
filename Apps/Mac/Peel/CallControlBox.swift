import SwiftUI
import PeelUI

/// What a `CallControlBox` is: a control; one held on (the microphone while
/// muted), filled brighter with no outline, as a toggle that is on looks
/// pushed in; a running share; or Leave.
enum CallControlKind { case plain, held, sharing, leave }

/// A call control's box, the same on the call window's bar, the floating
/// bar and the sidebar card: 7 pt corners and outlined as `PeelButton`'s
/// `.outline`, a `callShare` tint with no outline while you share, filled
/// `destructive` for Leave. One or more `CallControlPart` buttons sit in
/// it, a 1 pt line (`CallControlLine`) between a control and its chevron.
///
///     CallControlBox(height: 40) {
///         Button(action: call.toggleMicrophone) { Image(systemName: "mic") }
///             .buttonStyle(CallControlPart(width: 44))
///         CallControlLine()
///         Button(action: showDevices) { Image(systemName: "chevron.up") }
///             .buttonStyle(CallControlPart(width: 26))
///     }
struct CallControlBox<Content: View>: View {
    let height: CGFloat
    var kind = CallControlKind.plain
    @ViewBuilder let content: Content

    private let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)

    var body: some View {
        HStack(spacing: 0) { content }
            .font(Theme.font(13, .medium))
            .foregroundStyle(foreground)
            .frame(height: height)
            .background(background, in: shape)
            .overlay { if kind == .plain { shape.strokeBorder(Theme.inputBorder) } }
            .clipShape(shape)
            .environment(\.callControlKind, kind)
    }

    private var foreground: Color {
        switch kind {
        case .plain, .held: Theme.text
        case .sharing: Theme.callShare
        case .leave: Theme.buttonText
        }
    }

    private var background: Color {
        switch kind {
        case .plain: Theme.fieldFill
        case .held: Theme.inputBorder
        case .sharing: Theme.callShare.opacity(0.2)
        case .leave: Theme.destructive
        }
    }
}

/// The line between a control and its chevron in a `CallControlBox`.
struct CallControlLine: View {
    @Environment(\.callControlKind) private var kind

    var body: some View {
        switch kind {
        case .sharing: Theme.callShare.opacity(0.3).frame(width: 1)
        case .held: Theme.callBackground.opacity(0.35).frame(width: 1)
        case .plain, .leave: Theme.inputBorder.frame(width: 1)
        }
    }
}

/// A button inside a `CallControlBox`: its full height, `width` wide (or
/// as wide as its label with `padding` either side), lit under the pointer.
struct CallControlPart: ButtonStyle {
    var width: CGFloat?
    var padding: CGFloat = 12

    func makeBody(configuration: Configuration) -> some View {
        Chrome(configuration: configuration, width: width, padding: padding)
    }

    private struct Chrome: View {
        let configuration: Configuration
        let width: CGFloat?
        let padding: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.callControlKind) private var kind
        @State private var hovering = false

        var body: some View {
            configuration.label
                .padding(.horizontal, width == nil ? padding : 0)
                .frame(width: width)
                .frame(maxHeight: .infinity)
                .background(lit ? wash : .clear)
                .opacity(isEnabled ? 1 : 0.5)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .onChange(of: isEnabled) { if !isEnabled { hovering = false } }
        }

        private var lit: Bool { isEnabled && (hovering || configuration.isPressed) }

        private var wash: Color {
            switch kind {
            case .plain: Theme.hover
            case .held: Color.white.opacity(0.08)
            case .sharing: Theme.callShare.opacity(0.15)
            case .leave: Color.white.opacity(0.15)
            }
        }
    }
}

private struct CallControlKindKey: EnvironmentKey {
    static let defaultValue = CallControlKind.plain
}

private extension EnvironmentValues {
    var callControlKind: CallControlKind {
        get { self[CallControlKindKey.self] }
        set { self[CallControlKindKey.self] = newValue }
    }
}
