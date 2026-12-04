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
    @Environment(AppModel.self) private var model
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
    @State private var shareChevron = MenuAnchor()

    /// Every control's height: `PeelButton`'s `.md`, as the sidebar card's
    /// are its `.sm`, and the call window's its `.lg`.
    private static let height = PeelButton.Size.md.height
    private let panelShape = RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)

    var body: some View {
        HStack(spacing: 6) {
            handle
            chat
            Theme.callDivider.frame(width: 1, height: 20).padding(.horizontal, 2)
            CallControlBox(height: Self.height, kind: call.micOn ? .plain : .held) {
                Button(action: call.toggleMicrophone) {
                    Image(systemName: call.micOn ? "mic" : "mic.slash").font(.system(size: 14))
                }
                .buttonStyle(CallControlPart(width: Self.height))
                .disabled(call.micAccess == .refused)
                .help(call.micOn ? Text("Mute") : Text("Unmute"))
                .accessibilityLabel(call.micOn ? Text("Mute") : Text("Unmute"))
            }
            // Off is quiet, as in the call window: only Mute is pushed in.
            CallControlBox(height: Self.height) {
                Button(action: call.toggleCamera) {
                    Image(systemName: call.cameraOn ? "video" : "video.slash")
                        .font(.system(size: 14))
                        .foregroundStyle(call.cameraOn ? Theme.text : Theme.secondaryText)
                }
                .buttonStyle(CallControlPart(width: Self.height))
                .disabled(call.cameraAccess == .refused)
                .help(call.cameraOn ? Text("Turn camera off") : Text("Turn camera on"))
                .accessibilityLabel(call.cameraOn ? Text("Turn camera off") : Text("Turn camera on"))
            }
            share
            CallControlBox(height: Self.height, kind: .leave) {
                Button(action: leave) {
                    Image(systemName: "phone.down.fill").font(.system(size: 13))
                }
                .buttonStyle(CallControlPart(width: 40))
                .help("Leave the call")
                .accessibilityLabel("Leave the call")
            }
        }
        .padding(6)
        .background(Theme.callBackground, in: panelShape)
        .overlay { panelShape.strokeBorder(Theme.callDivider, lineWidth: 1) }
        .fixedSize()
    }

    /// The chat's picture, its name and the time, and who is on or what a
    /// share needs you to see: a click goes back to the call window. As wide
    /// as its words, up to 220 pt; at least wide enough for "Rec ·" and three
    /// faces with "+N", or a short name and "1:04:21", so the clock, someone
    /// joining or a recording starting doesn't move the controls.
    private var chat: some View {
        Button(action: returnToCall) {
            HStack(spacing: 10) {
                picture
                VStack(alignment: .leading, spacing: 1) {
                    // The name, cut short before the time is.
                    HStack(spacing: 8) {
                        title.font(Theme.font(13, .semibold)).lineLimit(1)
                        Spacer(minLength: 0)
                        CallStatusText(call: call, size: 12).layoutPriority(1)
                    }
                    detail.lineLimit(1)
                }
                .frame(minWidth: 116, alignment: .leading)
            }
            .padding(.leading, 4)
            .padding(.trailing, 10)
            .frame(maxWidth: 220, alignment: .leading)
            .frame(height: Self.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(ChatStyle())
        .help("Return to the call")
        .accessibilityLabel("Return to the call in \(call.title)")
    }

    @ViewBuilder private var picture: some View {
        if call.sharing != nil {
            Image(systemName: "display")
                .font(.system(size: 13))
                .foregroundStyle(Theme.callShare)
                .frame(width: 26, height: 26)
                .background(Theme.callShare.opacity(0.25), in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        } else {
            Group {
                if let conversation = model.conversations.first(where: { $0.chat == call.chat }) {
                    ConversationIcon(conversation: conversation, size: 26)
                } else if call.title.hasPrefix("#") {
                    TribeIcon(name: String(call.title.dropFirst()), url: nil, pubkey: call.chat, size: 26)
                } else {
                    Avatar(name: call.title, url: nil, size: 26, hue: model.hue(pubkey: call.chat, alias: nil, inTribe: false))
                }
            }
            // Live, or reconnecting.
            .overlay(alignment: .bottomTrailing) {
                OnlineDot(color: call.state == .connected ? Theme.confirmed : Theme.secondaryText)
                    .padding(2)
                    .background(Theme.callBackground, in: Circle())
                    .offset(x: 3, y: 3)
            }
        }
    }

    @ViewBuilder private var title: some View {
        switch call.sharing {
        case .display: Text("Sharing your screen")
        case .window: Text("Sharing a window")
        case .application: Text("Sharing an app")
        case nil: ChatTitle(title: call.title)
        }
    }

    /// Who is on: their faces, up to three then "+N", as the sidebar card
    /// stacks them, or "Only you", after "Rec" while it records. A share says
    /// so only when it needs you to look: paused, or showing Peel's own
    /// windows. Hidden is the default, so it says nothing.
    @ViewBuilder private var detail: some View {
        HStack(spacing: 5) {
            if call.sharing != nil, call.sharePaused {
                Text("Paused. No one sees it").foregroundStyle(Theme.secondaryText)
            } else if call.sharing == .display, call.sharingPeel {
                Label("Peel windows are showing", systemImage: "eye").foregroundStyle(Theme.attention)
            } else {
                if call.isRecording {
                    RecordingIndicator(short: true)
                    Text("·").foregroundStyle(Theme.secondaryText)
                }
                if call.people.count <= 1 {
                    Text("Only you").foregroundStyle(Theme.secondaryText)
                } else {
                    // Held to the line's height, so two lines still fit the bar.
                    CallPeopleStack(people: call.people, size: 14, border: Theme.callBackground)
                        .frame(height: 15)
                }
            }
        }
        .font(Theme.font(12))
        .labelStyle(PillDetailLabelStyle())
    }

    /// Share the entire screen, its chevron the call window's share menu; or,
    /// while sharing, Stop sharing and Pause.
    @ViewBuilder private var share: some View {
        if call.sharing != nil {
            CallControlBox(height: Self.height, kind: .sharing) {
                Button(action: call.stopScreenShare) {
                    Label("Stop sharing", systemImage: "stop.fill")
                }
                .buttonStyle(CallControlPart())
                .help("Stop sharing")
                CallControlLine()
                Button(action: call.toggleScreenSharePause) {
                    Image(systemName: call.sharePaused ? "play.fill" : "pause.fill").font(.system(size: 12))
                }
                .buttonStyle(CallControlPart(width: Self.height))
                .help(call.sharePaused ? Text("Resume sharing") : Text("Pause sharing"))
                .accessibilityLabel(call.sharePaused ? Text("Resume sharing") : Text("Pause sharing"))
            }
        } else {
            CallControlBox(height: Self.height) {
                Button { call.startScreenShare(.display) } label: {
                    Label("Share", systemImage: "rectangle.inset.filled.and.person.filled")
                }
                .buttonStyle(CallControlPart())
                .help(call.includePeelWindows ? Text("Share your entire screen, Peel windows included") : Text("Share your entire screen"))
                CallControlLine()
                Button(action: showShareMenu) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.secondaryText)
                }
                .buttonStyle(CallControlPart(width: 26))
                .menuAnchor(shareChevron)
                .help("Share the screen, a window or an app")
                .accessibilityLabel("Choose what to share")
            }
            .disabled(call.state != .connected)
        }
    }

    /// The call window's share menu, as a native menu: the bar never
    /// activates Peel, and Peel's own menus need it active to take the
    /// keyboard and close on a click elsewhere.
    private func showShareMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(.sectionHeader(title: String(localized: "Share")))
        for kind in ScreenShare.Content.allCases {
            menu.addItem(ActionMenuItem(kind.menuTitle, systemImage: kind.systemImage) { [call] in call.startScreenShare(kind) })
        }
        menu.addItem(.separator())
        let peel = ActionMenuItem(String(localized: "Include Peel windows"), systemImage: "macwindow.on.rectangle") { [call] in
            call.includePeelWindows.toggle()
        }
        peel.state = call.includePeelWindows ? .on : .off
        menu.addItem(peel)
        // Above the chevron, as the call window's opens: its top-left corner
        // goes where it is placed, and AppKit keeps it on the screen.
        let anchor = shareChevron.screenRect
        menu.popUp(positioning: nil, at: NSPoint(x: anchor.minX, y: anchor.maxY + 6 + menu.size.height), in: nil)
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

/// The detail line's icons, small beside their words.
private struct PillDetailLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 11))
            configuration.title
        }
    }
}

/// The chat on the bar: nothing until the pointer is over it, then the
/// controls' hover fill in their corners.
private struct ChatStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Chrome(configuration: configuration)
    }

    private struct Chrome: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .background(hovering || configuration.isPressed ? Theme.hover : .clear,
                            in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .onHover { hovering = $0 }
        }
    }
}

/// A native menu row that runs a closure.
@MainActor
private final class ActionMenuItem: NSMenuItem {
    private let run: @MainActor () -> Void

    init(_ title: String, systemImage: String, run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(runAction), keyEquivalent: "")
        target = self
        image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func runAction() { run() }
}

/// A view that does not let a mouse-down on it move the window.
private struct NoWindowDrag: NSViewRepresentable {
    private final class View: NSView {
        override var mouseDownCanMoveWindow: Bool { false }
    }

    func makeNSView(context: Context) -> NSView { View() }
    func updateNSView(_ view: NSView, context: Context) {}
}
