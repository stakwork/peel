import SwiftUI
import LiveKit
import PeelCore
import PeelUI

/// The call window (board C3): the chat and the running time on top, one
/// tile per person, and the control bar. Closing it (⌘W) leaves the call;
/// it closes itself when the call goes from anywhere else.
struct CallWindow: View {
    static let id = "call"

    @Environment(AppModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            if let call = model.calls.session {
                CallRoomView(call: call)
            } else {
                Color.clear
            }
        }
        // The chat panel takes its own width, so the stage keeps 560.
        .frame(minWidth: 560 + (model.calls.session?.chatOpen == true ? CallChatView.width : 0), minHeight: 400)
        .background(Theme.callBackground)
        .foregroundStyle(Theme.text)
        .ignoresSafeArea(edges: .top)
        .navigationTitle(model.calls.call?.title ?? String(localized: "Call"))
        .peelMenuHost()
        .onAppear { if model.calls.call == nil { dismissWindow(id: Self.id) } }
        .onChange(of: model.calls.call == nil) { _, gone in if gone { dismissWindow(id: Self.id) } }
        .onDisappear { model.calls.leave() }
    }

}

/// The running time, ticking only while connected; otherwise what the
/// connection is doing. In the window's title and the sidebar's bar.
struct CallStatusText: View {
    let call: CallSession
    let size: CGFloat

    var body: some View {
        Group {
            if call.state == .connected {
                TimelineView(.periodic(from: .now, by: 1)) { Text(call.status(at: $0.date)) }
            } else {
                Text(call.status(at: .now))
            }
        }
        .font(Theme.font(size))
        .monospacedDigit()
        .foregroundStyle(Theme.secondaryText)
        .lineLimit(1)
    }
}

/// How the call window lays its tiles out while nothing is focused: everyone
/// alike, or whoever speaks large with the others beside them.
enum CallLayout: String, CaseIterable {
    case grid, speaker

    var title: String { self == .grid ? String(localized: "Grid") : String(localized: "Speaker") }
    var systemImage: String { self == .grid ? "square.grid.2x2" : "rectangle.inset.filled" }
}

private struct CallRoomView: View {
    @Environment(AppModel.self) private var model
    let call: CallSession
    /// Kept across calls; the strip is hidden for this call only, so no
    /// later call opens with the others out of sight.
    @AppStorage("callLayout") private var layout = CallLayout.grid
    @State private var stripHidden = false
    @State private var window: NSWindow?
    @State private var notice = RecordingNotice()
    @State private var toast: String?
    @State private var bar = CallFloatingBar()
    /// A box's app in the large tile has the keyboard (`CallTileView.live`):
    /// Escape is the page's then.
    @State private var pageHasKeys = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                titleBar
                CallStage(call: call, layout: layout, stripHidden: stripHidden)
                CallControls(call: call)
            }
            if call.chatOpen {
                Theme.callDivider.frame(width: 1)
                CallChatView(call: call)
            }
        }
        .background(WindowReader { window = $0 })
        .onChange(of: window) {
            window?.collectionBehavior.insert(.fullScreenPrimary)
            keepOnTopChanged()
            if let window { bar.attach(window: window, call: call, leave: { model.calls.leave() }) } else { bar.detach() }
        }
        .onChange(of: call.keepOnTop) { keepOnTopChanged() }
        // Everyone on the call is told it is being recorded, and when it stops.
        .onChange(of: call.isRecording, initial: true) { _, recording in
            if let words = notice.update(recording) { toast = words }
        }
        .recordingToast($toast)
        .onChange(of: call.state) { bar.update() }
        // The floating bar must not outlive the call.
        .onDisappear { bar.detach() }
        // Escape goes back to the grid, but to a box's app while its page
        // has the keyboard. A button rather than `onExitCommand`, which
        // needs a focused view the call window usually lacks.
        .hiddenShortcut(.cancelAction, enabled: call.focus != nil && !pageHasKeys, action: call.showGrid)
        .onPreferenceChange(PageHasKeys.self) { pageHasKeys = $0 }
    }

    private func keepOnTopChanged() {
        window?.level = call.keepOnTop ? .floating : .normal
    }

    /// The chat, the running time and, while recorded, the indicator, centred
    /// in the title bar; Keep on top
    /// at its right.
    private var titleBar: some View {
        HStack(spacing: Theme.Space.sm) {
            ChatTitle(title: call.title)
                .font(Theme.font(13, .semibold))
                .lineLimit(1)
            CallStatusText(call: call, size: 13)
            if call.isRecording { RecordingIndicator() }
        }
        .padding(.horizontal, 110)
        .frame(maxWidth: .infinity)
        .frame(height: 38)
        .overlay(alignment: .trailing) {
            HStack(spacing: 2) {
                CallStripToggle(call: call, layout: layout, hidden: $stripHidden)
                layoutButton
                keepOnTop
            }
            .padding(.trailing, 10)
        }
        .overlay(alignment: .bottom) { Theme.callDivider.frame(height: 1) }
    }

    /// Grid or speaker.
    private var layoutButton: some View {
        MenuButton(help: "Layout", source: "call-layout") {
            [.header("Layout")] + CallLayout.allCases.map { option -> MenuEntry in
                .button(option.title, systemImage: option.systemImage, checked: layout == option) { layout = option }
            }
        } label: {
            Image(systemName: layout.systemImage)
        }
        .accessibilityLabel("Layout")
        .accessibilityValue(layout.title)
    }

    private var keepOnTop: some View {
        let on = call.keepOnTop
        return IconButton(help: on ? String(localized: "Stop keeping the call above other windows") : String(localized: "Keep the call above other windows")) {
            call.keepOnTop.toggle()
        } label: {
            if on {
                Image(systemName: "pin.fill").foregroundStyle(Theme.accent)
            } else {
                Image(systemName: "pin")
            }
        }
        .accessibilityValue(on ? Text("On") : Text("Off"))
    }
}

/// Whether a box's app in the large tile has the keyboard, and Escape with it.
private struct PageHasKeys: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// Hides the others beside the large tile, or shows them again; only while
/// one is large. A view of its own so the tiles it reads, which change as
/// people speak, redraw only it.
private struct CallStripToggle: View {
    let call: CallSession
    let layout: CallLayout
    @Binding var hidden: Bool

    var body: some View {
        if CallStage.main(of: call, layout: layout) != nil, call.tiles.count > 1 {
            IconButton(help: hidden ? String(localized: "Show everyone else beside the large tile") : String(localized: "Hide everyone else, for a larger view")) {
                hidden.toggle()
            } label: {
                Image(systemName: hidden ? "sidebar.right" : "rectangle.righthalf.inset.filled")
            }
            .accessibilityLabel(hidden ? Text("Show participants") : Text("Hide participants"))
        }
    }
}

/// The grid, or one tile large with everyone else in a strip beside it
/// (board C3's screen-share layout): the focused tile, else, in the speaker
/// layout, whoever speaks. The strip can be hidden.
private struct CallStage: View {
    let call: CallSession
    let layout: CallLayout
    let stripHidden: Bool

    /// The tile shown large, or nil for the grid.
    static func main(of call: CallSession, layout: CallLayout) -> CallSession.Tile? {
        guard let id = call.focus ?? (layout == .speaker ? call.activeSpeaker : nil) else { return nil }
        return call.tiles.first { $0.id == id }
    }

    var body: some View {
        if let main = Self.main(of: call, layout: layout) {
            let others = call.tiles.filter { $0.id != main.id }
            HStack(spacing: CallGrid.gap) {
                CallTileView(tile: main, avatarSize: 96, focused: call.focus == main.id, call: call.link) { call.toggleFocus(main.id) }
                if !others.isEmpty, !stripHidden { strip(others) }
            }
            .padding(Theme.Space.lg)
        } else {
            CallGrid(call: call)
        }
    }

    /// Everyone else, 200 pt wide, scrolling when they do not fit.
    private func strip(_ tiles: [CallSession.Tile]) -> some View {
        GeometryReader { geometry in
            let fill = (geometry.size.height - CallGrid.gap * CGFloat(tiles.count - 1)) / CGFloat(tiles.count)
            let height = min(150, max(112, fill))
            ScrollView {
                LazyVStack(spacing: CallGrid.gap) {
                    ForEach(tiles) { tile in
                        CallTileView(tile: tile, avatarSize: 52, focused: false) { call.toggleFocus(tile.id) }
                            .frame(height: height)
                    }
                }
            }
            .scrollIndicators(.automatic)
        }
        .frame(width: 200)
    }
}

/// "#design" with its "#" quiet, or a contact's name.
struct ChatTitle: View {
    let title: String

    var body: some View {
        if title.hasPrefix("#") {
            Text("#").foregroundStyle(Theme.secondaryText).fontWeight(.medium) + Text(title.dropFirst())
        } else {
            Text(title)
        }
    }
}

// MARK: - The grid

/// One tile per person: two side by side, then two by two, then three or
/// four across, scrolling when there are more than fit.
private struct CallGrid: View {
    let call: CallSession

    static let gap: CGFloat = 10
    private static let minTile: CGFloat = 140

    var body: some View {
        let tiles = call.tiles
        GeometryReader { geometry in
            let size = geometry.size
            let columns = tiles.count <= 1 ? 1 : tiles.count <= 4 ? 2 : tiles.count <= 9 ? 3 : 4
            let rows = (tiles.count + columns - 1) / columns
            let width = (size.width - Self.gap * CGFloat(columns - 1)) / CGFloat(columns)
            // One or two people keep a 16:11 frame; more fill the height,
            // down to a minimum, then scroll.
            let height = tiles.count <= 2
                ? min(width * 11 / 16, size.height)
                : max(Self.minTile, (size.height - Self.gap * CGFloat(rows - 1)) / CGFloat(rows))
            let tileWidth = tiles.count <= 2 ? height * 16 / 11 : width
            ScrollView {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.fixed(tileWidth), spacing: Self.gap), count: columns),
                    spacing: Self.gap
                ) {
                    ForEach(tiles) { tile in
                        CallTileView(tile: tile, avatarSize: min(96, height * 0.4), focused: false) { call.toggleFocus(tile.id) }
                            .frame(width: tileWidth, height: height)
                    }
                }
                .frame(minWidth: size.width, minHeight: size.height)
            }
            .scrollIndicators(.automatic)
        }
        .padding(Theme.Space.lg)
    }
}

/// A person or a shared screen. A click focuses it, or, on the focused
/// tile, goes back to the grid. Jamie's screen, large, is the app it shows
/// when that is a linked box's (stadeum plans/call-canvas.md §6.5): clicks
/// go to the page, and a button goes back.
private struct CallTileView: View {
    @Environment(AppModel.self) private var model
    let tile: CallSession.Tile
    let avatarSize: CGFloat
    let focused: Bool
    /// The call, for the large tile: Jamie's screen there may be its box's app.
    var call: CallLink? = nil
    let click: () -> Void
    /// The box's page for Jamie's screen while it is large (`Boxes.screen`),
    /// and the link it was opened for; nil keeps the video.
    @State private var page: (app: URL, request: OrgPageRequest)?
    /// That page has the keyboard.
    @State private var pageHasKeys = false

    var body: some View {
        Group {
            // Only for the link it was opened for: the large tile may be another's by now.
            if focused, let page, page.app == tile.app, model.boxes.shows(page.request) {
                live(page.request)
            } else {
                video
            }
        }
        .task(id: focused ? tile.app : nil) {
            page = nil
            pageHasKeys = false
            guard focused, let call, let app = tile.app else { return }
            let opened = await model.boxes.screen(app, in: call, from: tile.person.identity)
            if !Task.isCancelled { page = opened.map { (app, $0) } }
        }
    }

    private var name: String {
        let shown = model.avatar(of: tile.person)
        return tile.isScreen
            ? (tile.isYou ? String(localized: "Your screen") : String(localized: "\(shown.name)’s screen"))
            : (tile.isYou ? String(localized: "You") : shown.name)
    }

    /// The box's app in the video's place.
    private func live(_ page: OrgPageRequest) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
        return BoxPageView(page: page, failed: { self.page = nil; pageHasKeys = false }, keys: { pageHasKeys = $0 })
            .id(page.id)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Theme.divider, lineWidth: 1) }
            .overlay(alignment: .topTrailing) {
                IconButton("arrow.down.right.and.arrow.up.left", help: String(localized: "Show everyone"), action: click)
                    .background(Theme.callTag, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                    .padding(10)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: name))
            .preference(key: PageHasKeys.self, value: pageHasKeys)
    }

    private var video: some View {
        let shown = model.avatar(of: tile.person)
        let name = name
        return ZStack(alignment: .bottomLeading) {
            tile.isScreen ? Theme.callBackground : Theme.quote
            if let video = tile.video {
                // A screen is never cropped.
                // Clicks go to the tile, not to LiveKit's view.
                // When paused the track is muted, so the last frame stays.
                SwiftUIVideoView(video, layoutMode: tile.isScreen ? .fit : .fill)
                    .allowsHitTesting(false)
                    .overlay(alignment: .bottomTrailing) {
                        if tile.paused {
                            Image(systemName: "pause.circle.fill")
                                .font(.system(size: 18))
                                .foregroundStyle(Theme.secondaryText)
                                .padding(8)
                        }
                    }
            } else if tile.paused {
                VStack(spacing: 6) {
                    Image(systemName: "pause.circle")
                        .font(.system(size: 28))
                    Text("Sharing paused")
                        .font(Theme.font(13, .medium))
                }
                .foregroundStyle(Theme.secondaryText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Avatar(name: shown.avatarName, url: shown.photoURL, size: avatarSize, hue: shown.hue)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 6) {
                if tile.isScreen {
                    Image(systemName: "rectangle.inset.filled.and.person.filled")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondaryText)
                }
                if tile.muted {
                    Image(systemName: "mic.slash")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondaryText)
                        .accessibilityLabel("Muted")
                }
                Text(name)
                    .font(Theme.font(12, .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, Theme.Space.sm)
            .padding(.vertical, 3)
            .background(Theme.callTag, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            .padding(10)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .overlay {
            // The accent edge while they speak; a screen's own edge.
            if tile.speaking {
                RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous).strokeBorder(Theme.accent, lineWidth: 2)
            } else if tile.isScreen {
                RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous).strokeBorder(Theme.divider, lineWidth: 1)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .onTapGesture(perform: click)
        .help(focused ? Text("\(name) · Click or press Escape to go back") : Text("\(name) · Click to focus"))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tile.speaking ? Text("\(name), speaking") : Text(verbatim: name))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(focused ? Text("Goes back") : Text("Shows this large"))
    }
}

// MARK: - The control bar

private struct CallControls: View {
    @Environment(AppModel.self) private var model
    @Environment(\.menuPresenter) private var presenter
    let call: CallSession

    /// Each chevron's frame, to open the device menu beside.
    @State private var micChevron = MenuAnchor()
    @State private var cameraChevron = MenuAnchor()
    @State private var shareChevron = MenuAnchor()

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                segment(
                    systemImage: call.micOn ? "mic" : "mic.slash", on: call.micOn,
                    label: call.micOn ? "Mute" : "Unmute", key: "A", chevron: micChevron,
                    refused: call.micAccess == .refused, action: call.toggleMicrophone
                )
                segment(
                    systemImage: call.cameraOn ? "video" : "video.slash", on: call.cameraOn,
                    label: call.cameraOn ? "Turn camera off" : "Turn camera on", key: "V", chevron: cameraChevron,
                    refused: call.cameraAccess == .refused, action: call.toggleCamera
                )
                share
                chat
                Button {
                    model.calls.leave()
                } label: {
                    pill("phone.down.fill", String(localized: "Leave"), weight: .bold, text: Theme.buttonText, fill: Theme.destructive)
                        .padding(.horizontal, Theme.Space.xs)
                }
                .buttonStyle(.plain)
                .help("Leave the call (⌘W)")
            }
            notes
        }
        .padding(.horizontal, Theme.Space.lg)
        .padding(.top, Theme.Space.xs)
        .padding(.bottom, 18)
    }

    /// Opens or closes the chat panel; the unread count shows while it is closed.
    private var chat: some View {
        let open = call.chatOpen
        return Button { call.setChatOpen(!open) } label: {
            pill(open ? "bubble.left.fill" : "bubble.left", String(localized: "Chat"), weight: .medium, text: Theme.text, fill: Theme.hover)
        }
        .buttonStyle(.plain)
        .keyboardShortcut("c", modifiers: [.command, .shift])
        .help(open ? Text("Hide chat (⌘⇧C)") : Text("Show chat (⌘⇧C)"))
        .accessibilityLabel(call.chatUnread > 0 && !open ? Text("Chat, \(call.chatUnread) unread") : Text("Chat"))
        .overlay(alignment: .topTrailing) {
            if call.chatUnread > 0, !open {
                Badge(count: call.chatUnread).offset(x: 6, y: -6).allowsHitTesting(false)
            }
        }
    }

    /// Share starts on the entire screen, its chevron offers a window or an
    /// app; while you share, Stop sharing and Pause sit in one purple box,
    /// as in the floating bar, so pausing reads as part of the share.
    @ViewBuilder private var share: some View {
        if call.sharing != nil {
            HStack(spacing: 2) {
                Button { call.stopScreenShare() } label: {
                    pill("rectangle.inset.filled.and.person.filled", String(localized: "Stop sharing"), weight: .medium,
                         text: Theme.buttonText, fill: Theme.callShare)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .help("Stop sharing (⌘⇧S)")
                Button { call.toggleScreenSharePause() } label: {
                    pill(call.sharePaused ? "play.fill" : "pause.fill", call.sharePaused ? String(localized: "Resume") : String(localized: "Pause"), weight: .medium,
                         text: Theme.buttonText, fill: Theme.callShare)
                }
                .buttonStyle(.plain)
                .help(call.sharePaused ? Text("Resume sharing") : Text("Pause sharing"))
                .accessibilityLabel(call.sharePaused ? Text("Resume sharing") : Text("Pause sharing"))
                // The share menu stays reachable mid-share, for Peel's windows.
                chevron(shareChevron, help: String(localized: "Include or leave out Peel's windows"), label: String(localized: "Share options")) {
                    showShareMenu(at: shareChevron)
                }
            }
            .padding(2)
            .background(Theme.callShare.opacity(0.25), in: RoundedRectangle(cornerRadius: Theme.Radius.card + 2, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card + 2, style: .continuous).strokeBorder(Theme.callShare, lineWidth: 1.5))
        } else {
            shareSegment
        }
    }

    /// The Share control and its chevron, which opens the share menu.
    private var shareSegment: some View {
        let unavailable = call.state != .connected
        return HStack(spacing: 0) {
            Button { call.startScreenShare(.display) } label: {
                pill("rectangle.inset.filled.and.person.filled", String(localized: "Share"), weight: .medium, text: Theme.text, fill: .clear)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .help("Share your entire screen (⌘⇧S)")
            Theme.callChevronLine.frame(width: 1)
            chevron(shareChevron, help: String(localized: "Share the screen, a window or an app"), label: String(localized: "Choose what to share")) {
                showShareMenu(at: shareChevron)
            }
        }
        .frame(height: 44)
        .background(Theme.hover, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        .disabled(unavailable)
        .opacity(unavailable ? 0.45 : 1)
    }

    /// A labelled control in the bar: Share and Leave.
    private func pill(_ systemImage: String, _ title: String, weight: Font.Weight, text: Color, fill: Color) -> some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: systemImage).font(.system(size: 14))
            Text(title).font(Theme.font(13, weight))
        }
        .foregroundStyle(text)
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(fill, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        .contentShape(Rectangle())
    }

    /// A control and its chevron, which opens the device menu.
    private func segment(
        systemImage: String, on: Bool, label: String, key: String, chevron: MenuAnchor, refused: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 0) {
            Button(action: action) {
                Image(systemName: systemImage)
                    .font(.system(size: 16))
                    .foregroundStyle(on ? Theme.text : Theme.secondaryText)
                    .frame(minWidth: 48, maxHeight: .infinity)
                    .padding(.horizontal, 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(refused)
            .keyboardShortcut(KeyEquivalent(Character(key.lowercased())), modifiers: [.command, .shift])
            .help("\(label) (⌘⇧\(key))")
            .accessibilityLabel(label)
            Theme.callChevronLine.frame(width: 1)
            self.chevron(chevron, help: String(localized: "Microphone, speaker and camera"), label: String(localized: "Choose devices")) {
                showDevices(at: chevron)
            }
        }
        .frame(height: 44)
        .background(Theme.hover, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        .opacity(refused ? 0.45 : 1)
    }

    /// The chevron half of a segment, which opens a menu beside `anchor`.
    private func chevron(_ anchor: MenuAnchor, help: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "chevron.up")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.secondaryText)
                .frame(width: 26)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label)
        .menuAnchor(anchor)
    }

    /// Quiet lines under the bar: access macOS refused, a device that went,
    /// a connection that was lost.
    @ViewBuilder private var notes: some View {
        if let notice = call.encryptionNotice {
            note(notice)
        }
        if let sharing = call.sharing {
            if call.sharePaused {
                note(String(localized: "Sharing paused: no one sees your screen"), action: String(localized: "Resume"), perform: call.resumeScreenShare)
            } else {
                note(sharing.note(includingPeel: call.sharingIncludesPeel), action: String(localized: "Stop"), perform: call.stopScreenShare)
            }
        }
        let micRefused = call.micAccess == .refused, cameraRefused = call.cameraAccess == .refused
        if micRefused || cameraRefused {
            let refusedText = micRefused && cameraRefused ? String(localized: "Can't use the microphone or the camera")
                : micRefused ? String(localized: "Can't use the microphone") : String(localized: "Can't use the camera")
            note(refusedText, action: String(localized: "Open System Settings")) {
                let pane = call.micAccess == .refused ? "Privacy_Microphone" : "Privacy_Camera"
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        if let notice = call.deviceNotice {
            if let offer = call.micSwitchOffer {
                note(notice, action: String(localized: "Switch to \(offer.name)")) { call.switchToBuiltInMicrophone() }
            } else {
                note(notice)
            }
        }
        if call.state == .lost {
            note(model.calls.failures[call.link.room]
                    ?? (call.connectedAt == nil ? String(localized: "Could not connect to the call") : String(localized: "Lost the connection to the call")),
                 action: model.calls.joiningRoom == call.link.room ? nil : String(localized: "Rejoin")) { model.calls.rejoin() }
        }
    }

    private func note(_ text: String, action: String? = nil, perform: @escaping () -> Void = {}) -> some View {
        HStack(spacing: Theme.Space.xs) {
            Text(text).foregroundStyle(Theme.secondaryText)
            if let action {
                Text("·").foregroundStyle(Theme.secondaryText)
                Button(action, action: perform).buttonStyle(.peel(.link, size: .sm))
            }
        }
        .font(Theme.font(12))
    }

    private func showDevices(at anchor: MenuAnchor) {
        func section(_ title: String, _ devices: [CallSession.Device], chosen: String?, choose: @escaping (String) -> Void) -> [MenuEntry] {
            [.header(title)] + (devices.isEmpty
                ? [.view(AnyView(Text("None found").font(Theme.font(13)).foregroundStyle(Theme.secondaryText).padding(.horizontal, 33).padding(.vertical, Theme.Space.xs)))]
                : devices.map { device in .button(device.name, checked: device.id == chosen) { choose(device.id) } })
        }
        // Jamie's voice, for the whole call, while Jamie is on it.
        let speaks = call.jamieSpeaks
        let jamie: [MenuEntry] = call.jamieInCall
            ? [.header("Jamie"), .button("Speak replies aloud", checked: speaks) { call.setJamieSpeaks(!speaks) }]
            : []
        let entries = [MenuEntry].sections(
            section(String(localized: "Microphone"), call.microphones, chosen: call.microphone, choose: call.chooseMicrophone),
            section(String(localized: "Speaker"), call.speakers, chosen: call.speaker, choose: call.chooseSpeaker),
            section(String(localized: "Camera"), call.cameras, chosen: call.camera, choose: call.chooseCamera),
            jamie
        )
        presenter?.show(entries, at: anchor, source: "call-devices", minWidth: 268)
    }

    /// What the picker opens on: the entire screen, a window or an app.
    private func showShareMenu(at anchor: MenuAnchor) {
        let starts: [MenuEntry] = call.sharing != nil ? [] : [
            .header("Share"),
            .button("Entire screen", systemImage: "display") { call.startScreenShare(.display) },
            .button("A window", systemImage: "macwindow") { call.startScreenShare(.window) },
            .button("An app", systemImage: "app") { call.startScreenShare(.application) },
            .divider,
        ]
        let entries: [MenuEntry] = starts + [
            .button("Include Peel windows", systemImage: "macwindow.on.rectangle", checked: call.includePeelWindows) { call.setIncludePeelWindows(!call.includePeelWindows) },
        ]
        presenter?.show(entries, at: anchor, source: "call-share", minWidth: 200)
    }
}
