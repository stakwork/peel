import AVKit
import SwiftUI
import PeelCore
import PeelUI

/// The one video or recording playing, so starting another pauses it. A
/// row's player pauses when the row leaves the screen (another chat, or
/// scrolled away) unless the viewer shows it full screen. Nothing plays
/// until clicked.
@MainActor @Observable
final class MediaPlayback {
    static let shared = MediaPlayback()

    /// The attachment loaded in `player`, playing or paused.
    private(set) var current: Int64?
    private(set) var player: AVPlayer?
    private(set) var playing = false
    private(set) var muted = false
    /// Where `current` is, in seconds.
    private(set) var time: TimeInterval = 0
    /// The video the viewer shows: it plays on while its row is off screen.
    private(set) var fullScreen: Int64?

    @ObservationIgnored private var observer: Any?

    /// The player for `id`, made (and any other stopped) when it is not the current one.
    @discardableResult
    func load(_ id: Int64, file: URL) -> AVPlayer {
        if current == id, let player { return player }
        stop()
        let player = AVPlayer(playerItem: AVPlayerItem(asset: MediaInfo.asset(file)))
        player.isMuted = muted
        // Fires as time passes, and when playback starts, stops or jumps.
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.update(time) }
        }
        self.player = player
        current = id
        time = 0
        return player
    }

    func toggle(_ id: Int64, file: URL) {
        if current == id, playing { player?.pause() } else { play(id, file: file) }
    }

    func play(_ id: Int64, file: URL) {
        let player = load(id, file: file)
        // From the start again once it has finished.
        if let item = player.currentItem, item.duration.isNumeric, item.currentTime() >= item.duration - CMTime(value: 1, timescale: 10) {
            player.seek(to: .zero)
        }
        player.play()
    }

    func seek(_ id: Int64, file: URL, to seconds: TimeInterval) {
        let player = load(id, file: file)
        time = seconds
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func toggleMute() {
        muted.toggle()
        player?.isMuted = muted
    }

    /// Its row left the screen.
    func left(_ id: Int64) {
        guard current == id, fullScreen != id else { return }
        player?.pause()
    }

    /// The viewer shows `id` from now on, loaded where its row left it.
    func showFullScreen(_ id: Int64, file: URL) {
        fullScreen = id
        load(id, file: file)
    }

    /// The viewer closed: what it showed pauses, and its row keeps the place.
    func closeFullScreen() {
        if let fullScreen, current == fullScreen { player?.pause() }
        fullScreen = nil
    }

    /// Space in the viewer: false when it shows no video.
    func toggleFullScreen() -> Bool {
        guard let player, let fullScreen, current == fullScreen else { return false }
        if playing { player.pause() } else { player.play() }
        return true
    }

    func stop() {
        player?.pause()
        if let observer { player?.removeTimeObserver(observer) }
        observer = nil
        player = nil
        current = nil
        playing = false
        time = 0
    }

    private func update(_ time: CMTime) {
        if time.isNumeric { self.time = time.seconds }
        let playing = player?.timeControlStatus != .paused
        if self.playing != playing { self.playing = playing }
        let muted = player?.isMuted ?? self.muted
        if self.muted != muted { self.muted = muted }
    }
}

extension AttachmentKind {
    /// The symbol for a video or a recording where a small mark stands for it.
    var symbol: String? {
        switch self {
        case .video: "video"
        case .audio: "waveform"
        case .image, .pdf, .text, .file: nil
        }
    }
}

/// Why a video tile or audio card cannot play; nil while it loads or plays.
private enum MediaStatus {
    case held(Int64?)
    /// A download that failed in a way that may pass: a retry is scheduled, a click tries now.
    case retry
    case failed
    /// Its upload failed and this Mac no longer has the file: Retry is on the row.
    case notUploaded
    case unplayable

    @MainActor init?(_ message: Message, _ handle: AttachmentHandle, unplayable: Bool) {
        if unplayable { self = .unplayable; return }
        switch handle.state {
        case .held(let size): self = .held(size)
        case .retrying: self = .retry
        case .failed: self = .failed
        case .idle where handle.file == nil && message.fromMe && message.uploadState == .failed: self = .notUploaded
        case .idle, .downloading, .ready: return nil
        }
    }

    /// "Video · 38.3 MB", "Audio not available".
    func text(_ label: String) -> String {
        switch self {
        case .held(let size): [label, AttachmentFormat.size(size)].compactMap { $0 }.joined(separator: " · ")
        case .retry: String(localized: "Couldn't download yet - tap to retry")
        case .failed: String(localized: "\(label) not available")
        case .notUploaded: String(localized: "Not uploaded")
        case .unplayable: String(localized: "Can't play this \(label.lowercased())")
        }
    }

    /// Whether a click can still play it (by loading it).
    var canLoad: Bool {
        switch self {
        case .held, .retry, .failed: true
        case .notUploaded, .unplayable: false
        }
    }
}

/// The downloads and file reads a video tile or audio card shares: it
/// downloads as it shows (up to the limit), reads the file's info once it
/// has one, and pauses when it leaves the screen.
private struct MediaLoading: ViewModifier {
    @Environment(AppModel.self) private var model
    let message: Message
    let file: URL?
    /// The file read and what it holds (nil info: not playable).
    @Binding var read: (file: URL, info: MediaInfo?)?

    /// What was read for `file`, or is cached from an earlier row.
    static func known(_ read: (file: URL, info: MediaInfo?)?, file: URL?) -> MediaInfo?? {
        read.flatMap { $0.file == file ? .some($0.info) : nil } ?? MediaInfoCache.shared.cached(file)
    }

    func body(content: Content) -> some View {
        content
            .autoDownload(message)
            .task(id: file) {
                guard let file, let kind = message.attachmentKind else { return }
                read = (file, await MediaInfoCache.shared.info(file, kind: kind))
            }
            .onDisappear { MediaPlayback.shared.left(message.id ?? 0) }
    }
}

// MARK: - Video

/// A video in a message, sized like an image: its poster frame with a play
/// button and its length; a click plays it in place (play, pause, scrub,
/// volume), a double-click or the corner button opens it in the viewer.
/// Until the frame is ready, a plain tile; one over the download limit
/// waits for Load.
struct VideoTile: View {
    @Environment(AppModel.self) private var model
    let message: Message

    @State private var read: (file: URL, info: MediaInfo?)?
    @State private var hovering = false
    @State private var scrubbing = false

    private var playback: MediaPlayback { .shared }
    private var id: Int64 { message.id ?? 0 }

    var body: some View {
        let handle = model.attachment(id)
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            tile(handle)
            if let saved = handle.savedTo { SavedNote(file: saved) }
        }
        .modifier(MediaLoading(message: message, file: handle.file, read: $read))
    }

    private func tile(_ handle: AttachmentHandle) -> some View {
        let file = handle.file
        let known = MediaLoading.known(read, file: file)
        let info = known ?? nil
        let frame = AttachmentFormat.fitted(width: info?.size?.width ?? 0, height: info?.size?.height ?? 0, maxSide: ImageTile.maxSide)
        let inline = playback.current == id ? playback.player : nil
        let showControls = hovering || scrubbing || (inline != nil && !playback.playing)
        return Group {
            if let inline, let file {
                PlayerSurface(player: inline, style: .none)
                    .overlay {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { openViewer() }
                            .onTapGesture { playback.toggle(id, file: file) }
                    }
                    .overlay(alignment: .bottom) {
                        InlineVideoControls(
                            id: id,
                            file: file,
                            duration: info?.duration,
                            visible: showControls,
                            scrubbing: $scrubbing
                        )
                    }
            } else {
                still(handle, info: info, unplayable: known != nil && info == nil)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { if info != nil { openViewer() } }
                    .onTapGesture { if info != nil, let file { playback.play(id, file: file) } }
            }
        }
        .overlay(alignment: .topTrailing) {
            if info != nil, showControls {
                Button(action: openViewer) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(.black.opacity(0.45), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Full screen (double-click)")
                .padding(Theme.Space.sm)
            }
        }
        .attachmentTile(fitted: frame, message: message, handle: handle)
        .onHover { hovering = $0 }
        .accessibilityLabel(message.content?.trimmed.nilIfEmpty ?? String(localized: "Video"))
    }

    /// The poster with play and length, or a plain tile saying where the video is.
    private func still(_ handle: AttachmentHandle, info: MediaInfo?, unplayable: Bool) -> some View {
        ZStack {
            if let poster = info?.poster {
                Image(decorative: poster, scale: 1).resizable().scaledToFill()
            } else {
                Theme.quote
            }
            if info != nil {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 44))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.45))
                    .shadow(color: .black.opacity(0.3), radius: 4)
            } else {
                waiting(handle, status: MediaStatus(message, handle, unplayable: unplayable))
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let duration = info?.duration {
                Text(MediaInfo.format(duration: duration))
                    .font(Theme.font(11, .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(Theme.Space.sm)
            }
        }
    }

    private func waiting(_ handle: AttachmentHandle, status: MediaStatus?) -> some View {
        VStack(spacing: Theme.Space.sm) {
            Image(systemName: AttachmentKind.video.symbol ?? "video")
                .font(.system(size: 22))
                .foregroundStyle(Theme.secondaryText)
            if model.awaitsManualDownload(message) {
                Text("Video").muted()
                Button("Download") { Task { await model.download(message) } }
                    .buttonStyle(.peel(.outline, size: .sm))
            } else if let status {
                Text(status.text(String(localized: "Video")))
                    .monospacedDigit()
                    .muted()
                    .help(handle.failureReason ?? "")
                if case .held = status {
                    Button("Load") { Task { await model.download(message) } }
                        .buttonStyle(.peel(.outline, size: .sm))
                }
                if case .retry = status {
                    Button("Retry") { Task { await model.download(message) } }
                        .buttonStyle(.peel(.outline, size: .sm))
                }
            } else if case .downloading = handle.state, let progress = handle.progress {
                TransferBar(label: String(localized: "Downloading"), progress: progress).padding(.horizontal, Theme.Space.md)
            } else if handle.isIdle {
                Text("Waiting to download").muted()
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .multilineTextAlignment(.center)
        .padding(Theme.Space.md)
    }

    private func openViewer() {
        model.showImages([message], at: 0)
    }
}

/// AVKit's player view: play, pause, scrub and volume, with no full-screen,
/// sharing or picture-in-picture buttons of its own. A double-click calls
/// `onDoubleClick`.
struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    let style: AVPlayerViewControlsStyle
    var onDoubleClick: (() -> Void)?

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = style
        view.showsFullScreenToggleButton = false
        view.showsSharingServiceButton = false
        view.allowsPictureInPicturePlayback = false
        view.videoGravity = .resizeAspect
        let doubleClick = NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleClicked))
        doubleClick.numberOfClicksRequired = 2
        doubleClick.delaysPrimaryMouseButtonEvents = false
        view.addGestureRecognizer(doubleClick)
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
        if view.controlsStyle != style { view.controlsStyle = style }
        context.coordinator.onDoubleClick = onDoubleClick
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        view.player = nil
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator: NSObject {
        var onDoubleClick: (() -> Void)?
        @objc func doubleClicked() { onDoubleClick?() }
    }
}

/// Compact hover controls for inline video playback in a chat tile:
/// scrubber, play/pause, time and mute. Built in SwiftUI rather than
/// AVKit's `.inline` style, whose fixed-width bar clips on narrow
/// portrait videos.
private struct InlineVideoControls: View {
    let id: Int64
    let file: URL
    let duration: TimeInterval?
    let visible: Bool
    @Binding var scrubbing: Bool

    private var playback: MediaPlayback { .shared }

    var body: some View {
        let playing = playback.current == id && playback.playing
        let current = playback.current == id ? playback.time : 0
        let fraction = VoiceMessage.fraction(current: current, total: duration)
        let canSeek = (duration ?? 0) > 0
        VStack(spacing: 2) {
            VideoScrubber(fraction: fraction, enabled: canSeek, scrubbing: $scrubbing) { x, width in
                if let duration {
                    playback.seek(id, file: file, to: VoiceMessage.seekTime(x: x, width: width, total: duration))
                }
            }
            HStack(spacing: Theme.Space.xs) {
                Button {
                    playback.toggle(id, file: file)
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(playing ? String(localized: "Pause") : String(localized: "Play"))

                Text(VoiceMessage.timeLabel(current: current, total: duration))
                    .font(Theme.font(10, .medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Spacer(minLength: 0)

                Button {
                    playback.toggleMute()
                } label: {
                    Image(systemName: playback.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(playback.muted ? String(localized: "Unmute") : String(localized: "Mute"))
            }
        }
        .padding(.horizontal, Theme.Space.sm)
        .padding(.top, Theme.Space.md)
        .padding(.bottom, Theme.Space.xs)
        .background(
            LinearGradient(
                colors: [.clear, .black.opacity(0.72)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .animation(.easeInOut(duration: 0.15), value: visible)
    }
}

/// A full-width scrubber over video: fills with `fraction`, and keeps its
/// knob inside the track so narrow tiles never clip it at 0% or 100%.
private struct VideoScrubber: View {
    let fraction: Double
    let enabled: Bool
    @Binding var scrubbing: Bool
    let seek: (_ x: Double, _ width: Double) -> Void

    var body: some View {
        GeometryReader { proxy in
            let width = max(0, proxy.size.width)
            let knob: CGFloat = 10
            let fillWidth = width * fraction
            let knobX = max(0, min(width - knob, fillWidth - knob / 2))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.32))
                Capsule().fill(.white).frame(width: fillWidth)
                Circle().fill(.white)
                    .frame(width: knob, height: knob)
                    .offset(x: knobX)
            }
            .frame(height: 3)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard enabled else { return }
                        scrubbing = true
                        seek(value.location.x, width)
                    }
                    .onEnded { _ in scrubbing = false }
            )
        }
        .frame(height: 16)
        .accessibilityElement()
        .accessibilityLabel(Text("Position", tableName: "Shared"))
        .accessibilityValue(String(localized: "\(Int(fraction * 100)) percent", table: "Shared"))
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 0.1 : -0.1
            if enabled { seek(min(1, max(0, fraction + step)) * 1000, 1000) }
        }
    }
}

// MARK: - Audio

/// A recording or audio file: play and pause, a scrubber, and the time.
/// It downloads as it shows up to the download limit; a larger one loads
/// on its first play.
struct AudioCard: View {
    @Environment(AppModel.self) private var model
    let message: Message

    @State private var read: (file: URL, info: MediaInfo?)?

    private var id: Int64 { message.id ?? 0 }

    var body: some View {
        let handle = model.attachment(id)
        let file = handle.file
        let known = MediaLoading.known(read, file: file)
        let info = known ?? nil
        let status = MediaStatus(message, handle, unplayable: known != nil && info == nil)
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            if let status {
                HStack(spacing: Theme.Space.md) {
                    // Held or failed, a click loads it (again) and plays.
                    PlayButton(message: message, handle: handle, disabled: !status.canLoad)
                    Text(status.text(String(localized: "Audio")))
                        .font(Theme.font(12))
                        .monospacedDigit()
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                // Downloaded, or on its way: the voice message's own controls
                // (play, a bar to seek, current / total, loading and failed),
                // shared with the phone. `MediaLoading` below does the download.
                VoiceControls(message: message, autoDownload: false)
            }
            AttachmentStatus(message: message, handle: handle, isRecording: true)
        }
        .attachmentCard()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(message.content?.trimmed.nilIfEmpty ?? String(localized: "Audio"))
        .modifier(MediaLoading(message: message, file: file, read: $read))
    }
}

/// The round play and pause button; a held recording loads, then plays.
private struct PlayButton: View {
    @Environment(AppModel.self) private var model
    let message: Message
    let handle: AttachmentHandle
    let disabled: Bool

    var body: some View {
        let playback = MediaPlayback.shared
        let playing = playback.current == message.id && playback.playing
        let busy: Bool = if case .downloading = handle.state { true } else { false }
        Button {
            if let id = message.id, let file = handle.file {
                playback.toggle(id, file: file)
            } else {
                Task { await model.play(message) }
            }
        } label: {
            Image(systemName: playing ? "pause.fill" : "play.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Theme.buttonText)
                .offset(x: playing ? 0 : 1)
                .buttonProgress(busy)
                .frame(width: 32, height: 32)
                .background(Theme.button, in: Circle())
                .contentShape(Circle())
                .environment(\.filledButton, true)
        }
        .buttonStyle(.plain)
        .disabled(busy || disabled || message.uploadState == .pending && handle.file == nil)
        .help(playing ? String(localized: "Pause") : String(localized: "Play"))
    }
}
