import AppKit
import SwiftUI
import PeelUI

/// The call's controls in a small pill that floats above other windows
/// while the call window is not the key window, so you can mute, share or
/// leave from another window or while sharing your screen. Hidden when the
/// call window is key again, closes, or the call ends.
///
/// Owned by the call window's view (`attach` on appear, `detach` on
/// disappear). The panel never takes the keyboard or activates Peel, so
/// clicking it leaves the call window as it was. It is out of every screen
/// capture (`sharingType = .none`; share filters come from the system
/// picker, so there is none to exclude it from).
@MainActor
final class CallFloatingBar {
    /// The bar shows while the call window is not key, during a call that
    /// is up (connected, or reconnecting).
    static func shouldShow(windowIsKey: Bool, state: CallSession.State, callPresent: Bool) -> Bool {
        guard callPresent, !windowIsKey else { return false }
        return state == .connected || state == .reconnecting
    }

    /// Where it was last dragged to, kept between shows and calls.
    private static var remembered: NSPoint?
    /// Distance from the bottom of the screen's visible area.
    private static let bottomInset: CGFloat = 15

    private var panel: CallBarPanel?
    private weak var window: NSWindow?
    private var call: CallSession?
    private weak var model: AppModel?
    private var leave: () -> Void = {}
    private var watches: [any NSObjectProtocol] = []
    private var moveWatch: (any NSObjectProtocol)?

    isolated deinit {
        watches.forEach(NotificationCenter.default.removeObserver)
        if let moveWatch { NotificationCenter.default.removeObserver(moveWatch) }
        panel?.close()
    }

    /// Follows `window`, the call window, for `call`. `leave` is the in-call
    /// Leave's own action; `model` gives the bar the chat's picture.
    func attach(window: NSWindow, call: CallSession, model: AppModel, leave: @escaping () -> Void) {
        detach()
        self.window = window
        self.call = call
        self.model = model
        self.leave = leave
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
        ]
        watches = names.map { name in
            center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                // The next key window is set only after the notification.
                MainActor.assumeIsolated { self?.update() }
            }
        }
        watches.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.detach() }
        })
        update()
    }

    /// Stops following and closes the panel.
    func detach() {
        watches.forEach(NotificationCenter.default.removeObserver)
        watches = []
        window = nil
        call = nil
        hide()
    }

    /// Shows or hides it for the call window's and the call's state now.
    func update() {
        guard let window, let call else { return hide() }
        // A menu or panel opened from the call window is not "away".
        let key = window.isKeyWindow || (NSApp.keyWindow.map { window.childWindows?.contains($0) == true } ?? false)
        if Self.shouldShow(windowIsKey: key, state: call.state, callPresent: true) { show(call) } else { hide() }
    }

    private func show(_ call: CallSession) {
        guard let window, let model else { return }
        let panel = self.panel ?? makePanel()
        if !panel.isVisible {
            let bar = CallFloatingBarView(call: call, returnToCall: { [weak window] in
                guard let window else { return }
                // The bar is a non-activating panel, so Peel is not the active
                // app; the cooperative `activate()` is refused then and the
                // window never came forward.
                NSApp.activate(ignoringOtherApps: true)
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            }, leave: leave, panel: { [weak panel] in panel }, moved: { Self.remembered = $0 })
            let host = NSHostingView(rootView: bar.environment(model))
            panel.contentView = host
            panel.setFrame(NSRect(origin: origin(for: host.fittingSize), size: host.fittingSize), display: true)
        }
        panel.orderFrontRegardless()
    }

    private func hide() {
        guard let panel else { return }
        panel.orderOut(nil)
        // Nothing keeps drawing, or ticking, while it is hidden.
        panel.contentView = nil
    }

    private func makePanel() -> CallBarPanel {
        let panel = CallBarPanel()
        self.panel = panel
        moveWatch = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak panel] _ in
            MainActor.assumeIsolated { if let panel, panel.isVisible { Self.remembered = panel.frame.origin } }
        }
        return panel
    }

    /// Where it was dragged to if that is still on a screen, else bottom
    /// centre of the main screen.
    private func origin(for size: CGSize) -> NSPoint {
        if let remembered = Self.remembered,
           NSScreen.screens.contains(where: { $0.visibleFrame.intersects(NSRect(origin: remembered, size: size)) }) {
            return remembered
        }
        let area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        return NSPoint(x: area.midX - size.width / 2, y: area.minY + Self.bottomInset)
    }
}

/// Borderless, non-activating and never key, on every Space and over
/// full-screen apps; dragged by its background.
@MainActor
private final class CallBarPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isMovableByWindowBackground = true
        // Never in a share or a screenshot.
        sharingType = .none
        appearance = NSAppearance(named: .darkAqua)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// A compact dark pill: the grip, the chat (back to the call), then the
/// controls: Mute, Camera, Share and Leave. While you share, the chat's line says
/// what the call sees.
private struct CallFloatingBarView: View {
    let call: CallSession
    let returnToCall: () -> Void
    let leave: () -> Void
    /// The panel this is shown in, to move it while the handle is dragged.
    let panel: () -> NSWindow?
    /// Called with the panel's origin when a drag ends.
    let moved: (NSPoint) -> Void

    /// The panel origin and mouse location (screen coordinates) when the
    /// current drag began. Screen coordinates, since the panel moves under
    /// the pointer and a window-relative location would feed back.
    @State private var dragStart: (origin: NSPoint, mouse: NSPoint)?
    @State private var hovering = false

    /// Every control's height: `PeelButton`'s `.md`, as the sidebar card's
    /// are its `.sm`, and the call window's its `.lg`. The chat block is
    /// taller (`CallChatBlock`).
    private static let height = PeelButton.Size.md.height
    private let panelShape = RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)

    var body: some View {
        HStack(spacing: 6) {
            handle
            CallChatBlock(call: call, ground: Theme.callBackground, action: returnToCall)
            Theme.callDivider.frame(width: 1, height: 20).padding(.horizontal, 2)
            CallMicControl(call: call, height: Self.height)
            CallCameraControl(call: call, height: Self.height)
            CallShareControl(call: call, height: Self.height)
            CallLeaveControl(height: Self.height, action: leave)
        }
        .padding(6)
        .background(Theme.callBackground, in: panelShape)
        .overlay { panelShape.strokeBorder(Theme.callDivider, lineWidth: 1) }
        .fixedSize()
    }

    /// A grip on the left that drags the panel.
    private var handle: some View {
        // Drawn rather than an SF Symbol so it can't fail to render.
        HStack(spacing: 3) {
            ForEach(0..<2, id: \.self) { _ in
                VStack(spacing: 3) {
                    ForEach(0..<3, id: \.self) { _ in
                        Circle().frame(width: 3.5, height: 3.5)
                    }
                }
            }
        }
        .foregroundStyle(Color.white.opacity(0.55))
        .accessibilityHidden(true)
            .frame(width: 28, height: IconButton<Image>.Size.md.side)
            .contentShape(Rectangle())
            // The panel is movable by its background; this keeps that from
            // moving it a second time under the gesture.
            .background(NoWindowDrag())
            .onHover { inside in
                guard inside != hovering else { return }
                hovering = inside
                if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
            }
            .onDisappear {
                if hovering {
                    hovering = false
                    NSCursor.pop()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { _ in
                        guard let panel = panel() else { return }
                        let mouse = NSEvent.mouseLocation
                        let start = dragStart ?? (origin: panel.frame.origin, mouse: mouse)
                        dragStart = start
                        panel.setFrameOrigin(NSPoint(x: start.origin.x + mouse.x - start.mouse.x,
                                                     y: start.origin.y + mouse.y - start.mouse.y))
                    }
                    .onEnded { _ in
                        dragStart = nil
                        // Explicit, rather than relying on didMoveNotification.
                        if let panel = panel() { moved(panel.frame.origin) }
                    }
            )
            .help("Drag to move")
            .accessibilityLabel("Move call bar")
    }
}

/// A view that does not let a mouse-down on it move the window.
private struct NoWindowDrag: NSViewRepresentable {
    private final class View: NSView {
        override var mouseDownCanMoveWindow: Bool { false }
    }

    func makeNSView(context: Context) -> NSView { View() }
    func updateNSView(_ view: NSView, context: Context) {}
}
