import AVFoundation
import Combine
import LiveKit
import os
import PeelCore
import PeelDiagnostics
import PeelUI
import SwiftUI
import UIKit

/// The call this iPhone is on: owns the LiveKit room for one call, its
/// microphone and camera, the audio session, and what the call screen and
/// the bar over the chats show of it. The Mac's `CallSession`, less what the
/// phone does not do (screen sharing, device menus, keep on top). The
/// ticket's token goes to LiveKit and is not kept.
///
/// The microphone starts on and the camera off; only the person who started
/// a video call starts with the camera on.
///
/// A link with a key (a box's Jamie is in the call) is joined end-to-end
/// encrypted with it (`CallRoom.options`), as the Mac's is; what will not
/// encrypt or decrypt is said (`encryptionNotice`), and nothing is ever
/// sent in the clear.
@MainActor @Observable
final class IOSCallSession {
    enum State: Equatable {
        case connecting, connected, reconnecting
        /// The connection is gone (or never came) and LiveKit gave up.
        case lost
    }

    /// One person in the grid, or a screen they share. Names and photos
    /// are what each joiner sent.
    struct Tile: Identifiable, Equatable {
        struct ID: Hashable {
            let identity: String
            let isScreen: Bool
        }

        let person: CallParticipant
        let isYou: Bool
        /// Their shared screen rather than them (shown, never started here).
        let isScreen: Bool
        var speaking: Bool
        var muted: Bool
        /// Their camera while it is on and arriving, or the screen they share.
        var video: VideoTrack?
        /// Jamie, the call's voice agent (`CallChatWire.isJamie`), not its screen.
        var isJamie = false
        /// On Jamie's screen: the app it shows (`CallChatWire.jamieScreen`),
        /// live in its place when it is a linked box's (`Boxes.screen`).
        var app: URL?
        var id: ID { ID(identity: person.identity, isScreen: isScreen) }

        static func == (a: Tile, b: Tile) -> Bool {
            a.person == b.person && a.isYou == b.isYou && a.isScreen == b.isScreen && a.speaking == b.speaking
                && a.muted == b.muted && a.video === b.video && a.isJamie == b.isJamie
                && a.app == b.app
        }
    }

    /// iOS's answer for the microphone or the camera.
    enum Access { case allowed, undecided, refused }

    let link: CallLink
    let chat: String
    /// "#tribe" or the contact, as the call began.
    let title: String
    /// This side's identity on the call (the token's), to tell you apart
    /// in the presence feed.
    let identity: String
    /// Called when a newer device on this account joins the call.
    @ObservationIgnored var movedAway: (() -> Void)?
    /// Called when the system's call screen (CallKit) ends the call.
    @ObservationIgnored var onSystemEnd: (() -> Void)?
    @ObservationIgnored private let callKit = CallKitCoordinator()
    @ObservationIgnored private let handoff: CallHandoff?
    /// Whether the person chose to stay on both devices: the announcement
    /// on connecting says so, and an earlier device does not leave.
    @ObservationIgnored private let stay: Bool
    private(set) var state = State.connecting
    /// When the room first connected: the running time counts from here.
    private(set) var connectedAt: Date?
    /// When the first participant joined the room, the earliest seen; the
    /// timer counts from it so everyone's agrees.
    private(set) var callStartedAt: Date?
    /// Everyone on the call, the others in the order they joined, you last.
    private(set) var tiles: [Tile] = []
    private(set) var micOn = false
    /// Whether the call is recorded: by the call server (the room says
    /// so), or on the canvas by a box's Jamie (its `recording` attribute,
    /// `CallChatWire.jamieRecords`). Everyone on it must be told.
    private(set) var isRecording = false
    /// What will not encrypt or decrypt on an encrypted call
    /// (`CallEncryption`), said before anything else; nil while nothing fails.
    private(set) var encryptionNotice: String?
    private(set) var cameraOn = false
    /// Whether you last chose the camera on (or started a video call):
    /// what a rejoin brings back.
    @ObservationIgnored private(set) var wantsCamera: Bool
    private(set) var micAccess = Access.undecided
    private(set) var cameraAccess = Access.undecided
    /// Something that went wrong mid-call, said quietly under the bar.
    private(set) var deviceNotice: String?
    /// The tile shown large with the others in a strip under it; nil for
    /// the grid. A screen someone starts sharing takes it.
    private(set) var focus: Tile.ID?
    /// Everyone on the call, for the bar over the chats; apart from the
    /// tiles so speaking and muting do not redraw it.
    private(set) var people: [CallParticipant] = []
    /// Jamie says its replies aloud, as its `tts` attribute has it; false
    /// while Jamie is not in the call.
    private(set) var jamieSpeaks = false
    /// Jamie's identity on the call, the one participant the voice toggle
    /// goes to.
    @ObservationIgnored private var jamieIdentity: Participant.Identity?

    /// A call is on: it owns the audio session, so voice messages played or
    /// recorded meanwhile neither change its category nor deactivate it.
    static private(set) var isLive = false

    /// One room per call, encrypted with the link's key when it has one.
    @ObservationIgnored private let room: Room
    @ObservationIgnored private var encryption = CallEncryption()
    /// Hears the room's encryption state; the room holds its delegates weakly.
    @ObservationIgnored private var encryptionWatch: CallEncryptionWatch?
    @ObservationIgnored private var connecting: Task<Void, Never>?
    @ObservationIgnored private var failed = false
    @ObservationIgnored private var leaving = false
    /// The microphone's changes, one after another: a toggle, a re-acquire
    /// after an interruption and the first turning on never overlap, and none
    /// can leave a flag stuck (there is none to stick).
    @ObservationIgnored private var micQueue: Task<Void, Never>?
    /// Whether the microphone is meant to be on, as last asked for.
    @ObservationIgnored private var wantsMic = false
    @ObservationIgnored private let routeLog = Logger(subsystem: "dev.peel.ios", category: "call-audio")
    @ObservationIgnored private var switchingCamera = false
    /// Whether the camera was on when the app went to the background, where
    /// iOS cannot capture it: it comes back on in the foreground.
    @ObservationIgnored private var resumeCameraOnForeground = false
    /// Every screen track seen on this call, so one that comes back after
    /// a pause or a reconnect does not take the focus again.
    @ObservationIgnored private var seenScreenTracks: Set<String> = []
    @ObservationIgnored private var changes: AnyCancellable?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    /// Each person as last read, by identity, with the name and metadata
    /// it was read from: the room changes many times a second while people
    /// speak, their metadata almost never.
    @ObservationIgnored private var readPeople: [String: (name: String?, metadata: String?, person: CallParticipant?)] = [:]

    init(ticket: CallTicket, link: CallLink, chat: String, title: String, camera: Bool, stay: Bool) {
        room = Room(roomOptions: CallRoom.options(for: link))
        self.link = link
        self.chat = chat
        self.title = title
        identity = ticket.identity
        handoff = ticket.handoff
        self.stay = stay
        wantsCamera = camera
        Self.isLive = true
        refreshAccess()
        callKit.onSystemEnd = { [weak self] in
            guard let self, !self.leaving else { return }
            self.onSystemEnd?()
        }
        callKit.onMuteRequest = { [weak self] muted in
            guard let self, !self.leaving else { return }
            self.enqueueMic { await self.setMicrophoneNow(!muted, trigger: .system) }
        }
        callKit.onAudioActivated = { [weak self] in
            guard let self, !self.leaving else { return }
            Self.ensureAudioSessionActive()
        }
        callKit.start(title: title, video: camera)
        // LiveKit tells SwiftUI on the main queue after each change to the
        // room, a participant or a track (audio levels included, several
        // times a second per speaker); the tiles are worked out from it at
        // most ten times a second.
        changes = room.objectWillChange
            .throttle(for: .milliseconds(100), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        // Back from Settings with access granted, or taken away.
        observers = [
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    Diagnostics.recordCallAudio(.scene, scenePhase: .active)
                    self?.enteredForeground()
                }
            },
            NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    if self?.leaving == false { Diagnostics.recordCallAudio(.scene, scenePhase: .inactive) }
                }
            },
            NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.enteredForeground() }
            },
            // The camera cannot capture in the background; the audio goes on.
            NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    Diagnostics.recordCallAudio(.scene, scenePhase: .background)
                    self?.enteredBackground()
                }
            },
            // A phone call or Siri taking the audio, and giving it back.
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
            ) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                MainActor.assumeIsolated { self?.interrupted(type: raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:))) }
            },
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.leaving else { return }
                    self.routeLog.info("media services were reset")
                    Self.ensureAudioSessionActive()
                    self.enqueueMic { await self.ensureMicrophone(trigger: .reacquire, restart: true) }
                }
            },
            // Headphones in or out, a Bluetooth headset coming or going:
            // the session is set up again and the microphone reopened.
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
            ) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                MainActor.assumeIsolated { self?.routeChanged(reason: raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))) }
            },
        ]
        // Before the room connects, so a key that doesn't match is heard.
        if link.encryptionKey != nil {
            let watch = CallEncryptionWatch { [weak self] change in self?.encryptionChanged(change) }
            room.add(delegate: watch)
            encryptionWatch = watch
        }
        let url = ticket.serverURL.absoluteString, token = ticket.token
        connecting = Task { [weak self] in await self?.connect(url: url, token: token, camera: camera) }
        // Your own tile from the start, while the room connects.
        refresh()
    }

    /// Whether you are on the call, or on your way.
    var isOn: Bool { state != .lost }

    /// The running time while connected ("03:18", "1:02:07" past the hour),
    /// or what the connection is doing.
    func status(at now: Date) -> String {
        switch state {
        case .connecting: return String(localized: "Connecting…")
        case .reconnecting: return String(localized: "Reconnecting…")
        case .lost: return String(localized: "Disconnected")
        case .connected:
            guard let start = callStartedAt ?? connectedAt else { return "" }
            let seconds = Int(max(0, now.timeIntervalSince(start)))
            return Duration.seconds(seconds)
                .formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond(padMinuteToLength: 2)))
        }
    }

    private func connect(url: String, token: String, camera: Bool) async {
        await listenForHandoff()
        do {
            try await room.connect(url: url, token: token)
        } catch {
            failed = true
            refresh()
            return
        }
        guard !Task.isCancelled else { return }
        // A call meant to be encrypted that the room would not encrypt is
        // left before anything is published. The SDK makes its manager
        // whenever `encryptionOptions` are set, so this holds it to that;
        // a track published in the clear all the same is said
        // (`refreshEncryption`).
        if link.encryptionKey != nil, room.e2eeManager == nil {
            encryptionNotice = CallEncryption.unavailable
            failed = true
            await room.disconnect()
            refresh()
            return
        }
        refresh()
        callKit.connected()
        announce(stay: stay)
        // Not awaited by `leave`: a microphone prompt nobody answers must not
        // hold the call open.
        enqueueMic { await self.setMicrophoneNow(true, trigger: .toggle) }
        if camera { Task { await setCamera(true) } }
    }

    /// Leaves once a join still in flight has finished, so it cannot outlive
    /// the call; then gives the audio session back.
    func leave() async {
        guard !leaving else { return }
        leaving = true
        connecting?.cancel()
        await connecting?.value
        changes = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        await room.disconnect()
        callKit.end()
        Self.isLive = false
        Self.deactivateAudioSession()
    }

    // MARK: Audio session

    private func routeChanged(reason: AVAudioSession.RouteChangeReason?) {
        guard !leaving, let reason else { return }
        // A category change is LiveKit (or CallKit) setting the session up,
        // often as the microphone itself starts: acting on it would restart
        // the microphone again, in a loop.
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .override:
            break
        default:
            return
        }
        let route = AVAudioSession.sharedInstance().currentRoute
        let outputs = route.outputs.map(\.portName).joined(separator: ", ")
        routeLog.info("audio route changed (\(reason.rawValue)); now \(outputs)")
        Diagnostics.recordCallAudio(.routeChanged, routeReason: Int(reason.rawValue))
        guard state == .connected else { return }
        Self.ensureAudioSessionActive()
        enqueueMic { await self.ensureMicrophone(trigger: .route, restart: false) }
    }

    private func interrupted(type: AVAudioSession.InterruptionType?) {
        guard !leaving, let type else { return }
        switch type {
        case .began:
            routeLog.info("audio interruption began")
            Diagnostics.recordCallAudio(.interruptionBegan)
        case .ended:
            routeLog.info("audio interruption ended")
            Diagnostics.recordCallAudio(.interruptionEnded)
            Self.ensureAudioSessionActive()
            // The capture stopped with the interruption: start it again.
            if state == .connected { enqueueMic { await self.ensureMicrophone(trigger: .interruptionEnded, restart: true) } }
        @unknown default:
            break
        }
    }

    /// Back in the app: the audio session is checked, the microphone is
    /// checked and brought back if it is not really on, and the camera that
    /// the background took comes back. Runs on both "will enter foreground"
    /// and "did become active", which is harmless.
    private func enteredForeground() {
        guard !leaving else { return }
        refreshAccess()
        Self.ensureAudioSessionActive()
        refresh()
        logMic(.foreground)
        if state == .connected { enqueueMic { await self.ensureMicrophone(trigger: .foreground, restart: false) } }
        guard resumeCameraOnForeground else { return }
        resumeCameraOnForeground = false
        guard cameraAccess == .allowed else { return }
        Diagnostics.recordCallAudio(.cameraResumed)
        Task { await setCamera(true) }
    }

    /// Stops the camera, keeping `wantsCamera`, and never the microphone or
    /// the call: the audio goes on in the background.
    private func enteredBackground() {
        guard !leaving else { return }
        logMic(.background)
        guard cameraOn else { return }
        resumeCameraOnForeground = true
        Diagnostics.recordCallAudio(.cameraPaused)
        let wanted = wantsCamera
        Task {
            await setCamera(false)
            wantsCamera = wanted
            logMic(.background)
        }
    }

    /// Runs a microphone change after the ones before it have finished.
    private func enqueueMic(_ work: @escaping @MainActor () async -> Void) {
        let previous = micQueue
        micQueue = Task {
            await previous?.value
            guard !leaving else { return }
            await work()
        }
    }

    /// The microphone as the room has it, in the diagnostics.
    private func logMic(_ trigger: DiagnosticEvent.MicTrigger) {
        let publication = microphonePublication
        Diagnostics.recordCallAudio(
            .micState, micTrigger: trigger, micEnabled: room.localParticipant.isMicrophoneEnabled(),
            micPublicationMuted: publication?.isMuted, wantsMic: wantsMic)
    }

    /// Makes sure the microphone is published and not muted when it is meant
    /// to be on; with `restart` (capture may have stopped) it is turned off
    /// and on regardless. Turning on is tried again off and on when it fails.
    private func ensureMicrophone(trigger: DiagnosticEvent.MicTrigger, restart: Bool) async {
        guard wantsMic, !leaving else { return }
        let local = room.localParticipant
        let publication = microphonePublication
        if !restart, publication != nil, local.isMicrophoneEnabled() {
            refresh()
            logMic(trigger)
            return
        }
        do {
            if restart || publication != nil { try await local.setMicrophone(enabled: false) }
            try await local.setMicrophone(enabled: true)
            routeLog.info("microphone re-acquired")
        } catch {
            routeLog.error("microphone restart failed: \(String(describing: error))")
            do {
                try await local.setMicrophone(enabled: true)
            } catch {
                deviceNotice = String(localized: "Could not turn the microphone on")
            }
        }
        refresh()
        syncSystemMute()
        logMic(trigger)
    }

    /// The microphone's publication, if any (LiveKit keeps its lookup by source internal).
    private var microphonePublication: TrackPublication? {
        room.localParticipant.audioTracks.first { $0.source == .microphone }
    }

    /// Tells the system's call screen whether the microphone is muted.
    private func syncSystemMute() {
        callKit.reportMuted(!room.localParticipant.isMicrophoneEnabled())
    }

    /// Activates the audio session without choosing its category: LiveKit
    /// sets that up (and takes it down) with its audio engine, and setting it
    /// here as well made the two fight, the engine stopping the capture.
    static func ensureAudioSessionActive() {
        let session = AVAudioSession.sharedInstance()
        var ok = true
        do { try session.setActive(true) } catch { ok = false }
        let category: DiagnosticEvent.AudioCategory = switch session.category {
        case .playAndRecord: .playAndRecord
        case .playback: .playback
        case .record: .record
        default: .other
        }
        Diagnostics.recordCallAudio(.sessionActivated, ok: ok, category: category)
    }

    /// Lets other apps' audio come back.
    static func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Microphone and camera

    /// Turns the microphone on if it is off and off if it is on, as the
    /// room really has it when the change runs (not as the button last drew it).
    func toggleMicrophone() {
        enqueueMic { await self.setMicrophoneNow(!self.room.localParticipant.isMicrophoneEnabled(), trigger: .toggle) }
    }

    func toggleCamera() {
        Task { await setCamera(!cameraOn) }
    }

    /// Front and back cameras.
    func flipCamera() {
        guard cameraOn, let capturer = cameraCapturer else { return }
        Task { _ = try? await capturer.switchCameraPosition() }
    }

    /// Asks Jamie to say its replies aloud, or to stop, for everyone on the
    /// call. `jamieSpeaks` changes when Jamie answers, not here.
    func setJamieSpeaks(_ on: Bool) {
        guard let jamie = jamieIdentity, !leaving else { return }
        Task {
            do {
                try await room.localParticipant.publish(
                    data: CallChatWire.voice(on: on),
                    options: DataPublishOptions(destinationIdentities: [jamie], topic: CallChatWire.topic, reliable: true)
                )
            } catch {
                deviceNotice = String(localized: "Could not reach Jamie")
            }
        }
    }

    /// Turns the microphone on or off, to be run by `enqueueMic`; whatever
    /// happens, the state shown is read back from the room afterwards.
    private func setMicrophoneNow(_ on: Bool, trigger: DiagnosticEvent.MicTrigger) async {
        guard !leaving else { return }
        defer {
            refresh()
            syncSystemMute()
            logMic(trigger)
        }
        // Leaving may have happened while iOS asked.
        if on, await !mayUse(.audio) || leaving { return }
        wantsMic = on
        do {
            try await room.localParticipant.setMicrophone(enabled: on)
        } catch {
            if on { deviceNotice = String(localized: "Could not turn the microphone on") }
        }
    }

    /// Off unpublishes the camera rather than muting it, so the camera is
    /// released.
    private func setCamera(_ on: Bool) async {
        guard !switchingCamera, !leaving else { return }
        switchingCamera = true
        defer { switchingCamera = false }
        if on, await !mayUse(.video) || leaving { return }
        let local = room.localParticipant
        do {
            if on {
                try await local.setCamera(enabled: true)
                wantsCamera = true
            } else if let publication = local.firstCameraPublication as? LocalTrackPublication {
                try await local.unpublish(publication: publication)
                wantsCamera = false
            }
        } catch {
            if on { deviceNotice = String(localized: "Could not turn the camera on") }
        }
        refresh()
    }

    /// Asks iOS the first time; true when access is allowed.
    private func mayUse(_ media: AVMediaType) async -> Bool {
        if AVCaptureDevice.authorizationStatus(for: media) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: media)
        }
        refreshAccess()
        return (media == .audio ? micAccess : cameraAccess) == .allowed
    }

    private func refreshAccess() {
        func access(_ media: AVMediaType) -> Access {
            switch AVCaptureDevice.authorizationStatus(for: media) {
            case .authorized: .allowed
            case .notDetermined: .undecided
            default: .refused
            }
        }
        micAccess = access(.audio)
        cameraAccess = access(.video)
    }

    private var cameraCapturer: CameraCapturer? {
        (room.localParticipant.firstCameraVideoTrack as? LocalVideoTrack)?.capturer as? CameraCapturer
    }

    // MARK: Focus

    /// Tap a tile to focus it; tap the focused one for the grid again.
    func toggleFocus(_ id: Tile.ID) {
        focus = focus == id ? nil : id
    }

    func showGrid() {
        focus = nil
    }

    // MARK: The room

    /// Works the tiles and the state out from the room, after any change.
    private func refresh() {
        let local = room.localParticipant
        let others = room.remoteParticipants.values.sorted {
            ($0.joinedAt ?? .distantPast, $0.identity?.stringValue ?? "") < ($1.joinedAt ?? .distantPast, $1.identity?.stringValue ?? "")
        }
        // Shared screens first, then people; you last in each.
        let everyone: [(Participant, Bool)] = others.map { ($0, false) } + [(local, true)]
        let next = [true, false].flatMap { screen in everyone.compactMap { tile($0.0, isYou: $0.1, screen: screen) } }
        if next != tiles {
            tiles = next
            // Jamie by name, as the chat's count has it (`CallParticipant.isJamie`):
            // a Jamie without its `tts` attribute is still not a person here (you
            // always are).
            let everyone = next.filter { !$0.isScreen && ($0.isYou || !$0.person.isJamie) }.map(\.person)
            if everyone != people { people = everyone }
            refocus()
        }
        let mic = local.isMicrophoneEnabled(), cam = local.isCameraEnabled()
        if mic != micOn { micOn = mic }
        if cam != cameraOn { cameraOn = cam }
        let jamie = others.first(where: Self.isJamie)
        // Any Jamie's: one who joined first under that name cannot hide the box's.
        let recording = room.isRecording || others.contains { Self.isJamie($0) && CallChatWire.jamieRecords($0.attributes) }
        if recording != isRecording { isRecording = recording }
        refreshEncryption()
        jamieIdentity = jamie?.identity
        let speaks = jamie.map { CallChatWire.jamieSpeaks($0.attributes) } ?? false
        if speaks != jamieSpeaks { jamieSpeaks = speaks }

        let now: State
        switch room.connectionState {
        case .connected:
            now = .connected
            if connectedAt == nil { connectedAt = .now }
            let started = CallStart.earliest(
                callStartedAt,
                [room.localParticipant.joinedAt] + room.remoteParticipants.values.map(\.joinedAt))
            if started != callStartedAt { callStartedAt = started }
        case .reconnecting:
            now = .reconnecting
        case .connecting:
            now = connectedAt == nil ? .connecting : .reconnecting
        case .disconnected, .disconnecting:
            now = connectedAt == nil && !failed ? .connecting : .lost
        }
        if now != state {
            state = now
            if now == .lost { callKit.end(failed: true) }
        }
    }

    /// A screen someone shares that was not there before takes the focus
    /// (the newest, when several start). When the focused tile goes, the
    /// newest screen still shared takes it after a screen, and the grid
    /// comes back after a person.
    private func refocus() {
        let shared = tiles.filter { $0.isScreen && !$0.isYou }
        let started = shared.filter { tile in
            tile.video?.sid.map { seenScreenTracks.insert($0.stringValue).inserted } ?? false
        }
        if let newest = started.last?.id {
            focus = newest
        } else if let focus, !tiles.contains(where: { $0.id == focus }) {
            self.focus = focus.isScreen ? shared.last?.id : nil
        }
    }

    /// Their tile, or the tile of the screen they share (nil when they share none).
    private func tile(_ participant: Participant, isYou: Bool, screen: Bool) -> Tile? {
        let video = Self.video(of: participant, screen: screen)
        guard !screen || video != nil, let id = isYou ? identity : participant.identity?.stringValue,
              let person = person(id, name: participant.name, metadata: participant.metadata)
        else { return nil }
        let jamie = !isYou && Self.isJamie(participant)
        // Jamie keeps its track published with its voice off: muted is what it says.
        let quiet = jamie ? !CallChatWire.jamieSpeaks(participant.attributes) : !participant.isMicrophoneEnabled()
        return Tile(
            person: person, isYou: isYou, isScreen: screen, speaking: !screen && participant.isSpeaking,
            muted: !screen && quiet, video: video, isJamie: !screen && jamie,
            app: screen && jamie ? CallChatWire.jamieScreen(participant.attributes) : nil
        )
    }

    private static func isJamie(_ participant: Participant) -> Bool {
        CallChatWire.isJamie(name: participant.name, attributes: participant.attributes)
    }

    /// The screen they share, or their camera: the first video that is not
    /// a screen share, since some clients publish it with no source. A paused
    /// (muted) screen keeps its track, so its last frame stays up; a muted
    /// camera has none to show.
    private static func video(of participant: Participant, screen: Bool) -> VideoTrack? {
        participant.videoTracks
            .first { ($0.source == .screenShareVideo) == screen && (screen || !$0.isMuted) && $0.isSubscribed }
            .flatMap { $0.track as? VideoTrack }
    }

    private func person(_ id: String, name: String?, metadata: String?) -> CallParticipant? {
        if let read = readPeople[id], read.name == name, read.metadata == metadata { return read.person }
        let person = CallParticipant(identity: id, name: name, metadata: metadata)
        readPeople[id] = (name, metadata, person)
        return person
    }
}

// MARK: - Encryption

extension IOSCallSession {
    fileprivate func encryptionChanged(_ change: CallEncryptionWatch.Change) {
        guard !leaving else { return }
        switch change {
        case let .track(id, local, failed):
            encryption.track(id, whose: local ? .yours : .theirs(room.publisherName(ofTrack: id)), failed: failed)
        case .data:
            encryption.dataFailedToDecrypt()
        }
        if encryption.notice != encryptionNotice { encryptionNotice = encryption.notice }
    }

    /// Who publishes in the clear on an encrypted call, or, on a call in the
    /// clear, whether others encrypt it (a link posted without its key): from
    /// the room as it is, on each refresh.
    fileprivate func refreshEncryption() {
        guard !leaving else { return }
        let published = room.publishing()
        encryption.keepTracks(room.publicationIds)
        if link.encryptionKey != nil {
            encryption.published(clear: published.clear, othersEncrypt: false)
        } else {
            encryption.published(clear: [], othersEncrypt: published.othersEncrypt)
        }
        if encryption.notice != encryptionNotice { encryptionNotice = encryption.notice }
    }
}

// MARK: - Handoff

extension IOSCallSession {
    /// Tells this account's other devices on the call that this one has
    /// joined, so they leave it (`CallHandoff`).
    fileprivate func announce(stay: Bool = false) {
        guard let handoff else { return }
        Task { await handoff.announce(on: room, roomName: link.room, identity: identity, stay: stay) { [weak self] in self?.leaving ?? true } }
    }

    /// Leaves when a newer device on this account joins: set up before the
    /// room connects, so no announcement is missed.
    fileprivate func listenForHandoff() async {
        await handoff?.listen(on: room, roomName: link.room, me: identity) { [weak self] in
            guard let self, !self.leaving else { return }
            self.movedAway?()
        }
    }
}
