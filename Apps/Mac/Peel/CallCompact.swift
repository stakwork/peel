import AppKit
import SwiftUI
import PeelUI

// The floating call bar and the sidebar's call card are one design at two
// shapes: the same chat block, and the same controls at their own height.

/// The call at a glance, and the way back to it: the chat's picture, its name
/// and the time (a red dot before it while recorded), and who is on, or what
/// a share needs you to see. The floating bar and the sidebar card show the
/// same block; only the window, where everyone is on screen, goes without.
struct CallChatBlock: View {
    @Environment(AppModel.self) private var model
    let call: CallSession
    /// What it sits on: the ring around the online dot and the faces.
    let ground: Color
    /// Fill the width (the sidebar card) rather than fit the words up to
    /// 220 pt (the floating bar).
    var fills = false
    let action: () -> Void

    /// The call window's control height (40), taller than the bar's
    /// controls beside it (32), so the name and the faces have room between
    /// them: two lines in 32 touch the block's edges.
    private static let height = PeelButton.Size.lg.height

    /// As wide as its words, up to 220 pt; at least wide enough for five
    /// faces with "+N", or a short name, the recording dot and "1:04:21", so
    /// the clock, someone joining or a recording starting doesn't move what
    /// follows it.
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                picture
                VStack(alignment: .leading, spacing: 3) {
                    // The name, cut short before the time is. While sharing,
                    // the recording dot and time step aside so "Sharing your
                    // screen" fits without truncating.
                    HStack(spacing: 8) {
                        title.font(Theme.font(13, .semibold)).lineLimit(1)
                        if call.sharing == nil {
                            Spacer(minLength: 0)
                            // Recording is a red dot by the time, as a recorder shows it.
                            HStack(spacing: 5) {
                                if call.isRecording { RecordingIndicator(dotOnly: true) }
                                CallStatusText(call: call, size: 12)
                            }
                            .layoutPriority(1)
                        }
                    }
                    detail.lineLimit(1)
                }
                .frame(minWidth: fills ? 0 : 116, alignment: .leading)
            }
            .padding(.leading, 4)
            .padding(.trailing, 10)
            .frame(maxWidth: fills ? .infinity : 220, alignment: .leading)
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
            chatIcon
                // Live, or reconnecting.
                .overlay(alignment: .bottomTrailing) {
                    OnlineDot(color: call.state == .connected ? Theme.confirmed : Theme.secondaryText)
                        .padding(2)
                        .background(ground, in: Circle())
                        .offset(x: 3, y: 3)
                }
        }
    }

    /// The chat's own picture: its icon, a tribe's, or the person's avatar.
    @ViewBuilder private var chatIcon: some View {
        if let conversation = model.conversations.first(where: { $0.chat == call.chat }) {
            ConversationIcon(conversation: conversation, size: 26)
        } else if call.title.hasPrefix("#") {
            TribeIcon(name: String(call.title.dropFirst()), url: nil, pubkey: call.chat, size: 26)
        } else {
            Avatar(name: call.title, url: nil, size: 26, hue: model.hue(pubkey: call.chat, alias: nil, inTribe: false))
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

    /// Who is on: up to five faces, the latest to join first and without
    /// yours, then "+N"; or "Only you". A share says so only when it needs
    /// you to look: paused, or showing Peel's own windows. Hidden is the
    /// default, so it says nothing.
    @ViewBuilder private var detail: some View {
        HStack(spacing: 5) {
            if call.sharing != nil, call.sharePaused {
                Text("Paused. Showing last frame").foregroundStyle(Theme.secondaryText)
            } else if call.sharing == .display, call.sharingPeel {
                Label("Peel windows are showing", systemImage: "eye").foregroundStyle(Theme.attention)
            } else {
                if call.othersNewestFirst.isEmpty {
                    Text("Only you").foregroundStyle(Theme.secondaryText)
                } else {
                    // Held to its faces' height, so the line doesn't grow with the ring around them.
                    CallPeopleStack(people: call.people, size: 16, border: ground,
                                    faces: call.othersNewestFirst, limit: 5)
                        .frame(height: 17)
                }
            }
        }
        .font(Theme.font(12))
        .labelStyle(PillDetailLabelStyle())
    }
}

/// Share the entire screen, its chevron the call window's share menu; or,
/// while sharing, Stop and Pause. Icons only, as the floating bar and the
/// sidebar card are compact; each says what it does on hover.
struct CallShareControl: View {
    let call: CallSession
    let height: CGFloat
    @State private var shareChevron = MenuAnchor()

    var body: some View {
        if call.sharing != nil {
            CallControlBox(height: height, kind: .sharing) {
                Button(action: call.stopScreenShare) {
                    Image(systemName: "stop.fill").font(.system(size: 11))
                }
                .buttonStyle(CallControlPart(width: height))
                .help("Stop sharing")
                .accessibilityLabel("Stop sharing")
                CallControlLine()
                Button(action: call.toggleScreenSharePause) {
                    Image(systemName: call.sharePaused ? "play.fill" : "pause.fill").font(.system(size: 12))
                }
                .buttonStyle(CallControlPart(width: height))
                .help(call.sharePaused ? Text("Resume sharing") : Text("Pause sharing"))
                .accessibilityLabel(call.sharePaused ? Text("Resume sharing") : Text("Pause sharing"))
            }
        } else {
            CallControlBox(height: height) {
                Button { call.startScreenShare(.display) } label: {
                    Image(systemName: "rectangle.inset.filled.and.person.filled").font(.system(size: 12))
                }
                .buttonStyle(CallControlPart(width: height + 4))
                .help(call.includePeelWindows ? Text("Share your entire screen, Peel windows included") : Text("Share your entire screen"))
                .accessibilityLabel("Share")
                CallControlLine()
                Button(action: showShareMenu) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.secondaryText)
                }
                .buttonStyle(CallControlPart(width: 22))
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
}

/// Mute, pushed in while muted, as on the call window's bar. `shortcut`
/// gives it ⌘⇧A: the sidebar card's, in Peel's main window; the floating
/// bar never takes the keyboard.
struct CallMicControl: View {
    let call: CallSession
    let height: CGFloat
    var shortcut = false

    var body: some View {
        let label = call.micOn ? String(localized: "Mute") : String(localized: "Unmute")
        CallControlBox(height: height, kind: call.micOn ? .plain : .held) {
            Button(action: call.toggleMicrophone) {
                Image(systemName: call.micOn ? "mic" : "mic.slash").font(.system(size: height > 28 ? 14 : 13))
            }
            .buttonStyle(CallControlPart(width: height))
            .disabled(call.micAccess == .refused)
            .keyboardShortcut(shortcut ? KeyboardShortcut("a", modifiers: [.command, .shift]) : nil)
            .help(shortcut ? Text("\(label) (⌘⇧A)") : Text(label))
            .accessibilityLabel(label)
        }
    }
}

/// The camera. Off is quiet, as in the call window: only Mute is pushed in.
struct CallCameraControl: View {
    let call: CallSession
    let height: CGFloat

    var body: some View {
        CallControlBox(height: height) {
            Button(action: call.toggleCamera) {
                Image(systemName: call.cameraOn ? "video" : "video.slash")
                    .font(.system(size: height > 28 ? 14 : 13))
                    .foregroundStyle(call.cameraOn ? Theme.text : Theme.secondaryText)
            }
            .buttonStyle(CallControlPart(width: height))
            .disabled(call.cameraAccess == .refused)
            .help(call.cameraOn ? Text("Turn camera off") : Text("Turn camera on"))
            .accessibilityLabel(call.cameraOn ? Text("Turn camera off") : Text("Turn camera on"))
        }
    }
}

/// Leave, the one solid colour, a little wider than the controls.
struct CallLeaveControl: View {
    let height: CGFloat
    let action: () -> Void

    var body: some View {
        CallControlBox(height: height, kind: .leave) {
            Button(action: action) {
                Image(systemName: "phone.down.fill").font(.system(size: height > 28 ? 13 : 12))
            }
            .buttonStyle(CallControlPart(width: height + 8))
            .help("Leave the call")
            .accessibilityLabel("Leave the call")
        }
    }
}

/// The chat block's detail line: icons, small beside their words.
private struct PillDetailLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 11))
            configuration.title
        }
    }
}

/// The chat block: nothing until the pointer is over it, then the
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
