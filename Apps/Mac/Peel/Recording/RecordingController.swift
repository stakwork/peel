import AppKit
import AVFoundation
import Observation
import os
@preconcurrency import ScreenCaptureKit
import PeelAgent
import PeelCore
import PeelUI

/// Screen recording, v1 (docs/recording.md): a display, the microphone and
/// the camera bubble to an MP4 in Downloads, then its words from
/// Peel's strut as captions in the file. Owns
/// the glue; `ScreenRecorder`, `CameraBubblePanel`, `RecordingBarPanel` and
/// `RecordingMedia` do the work.
@MainActor @Observable
final class RecordingController {
    static let shared = RecordingController()

    enum Phase {
        case idle
        /// Asking for permissions, the display picker open.
        case picking
        /// The screen picked, the camera bubble and the bar up: waiting for Record.
        case ready
        /// Record clicked: starting screen and microphone capture before writing begins.
        case starting
        case recording
        /// Nothing being written, the capture still running.
        case paused
        /// Stopped, the file being finished.
        case stopping
    }

    /// A recording in the folder.
    struct Recording: Identifiable {
        let url: URL
        let created: Date
        let bytes: Int
        var id: URL { url }
        var name: String { url.deletingPathExtension().lastPathComponent }
    }

    private(set) var phase: Phase = .idle
    /// Seconds recorded, while recording.
    private(set) var elapsed: TimeInterval = 0
    /// How long until the recording reaches `longest`, once that is under a
    /// minute (`warning`): shown on the bar.
    private(set) var timeLeft: TimeInterval?
    /// That nothing is heard from the mic. Shown on the bar.
    private(set) var micNote: String?
    /// ✕'s menu (Start over, Discard) is open above the bar.
    var endMenuOpen = false {
        didSet { if endMenuOpen != oldValue { bar.showEndMenu(endMenuOpen) } }
    }
    /// What last went wrong, or why the last recording stopped on its own.
    private(set) var problem: String?
    /// What is in the folder, newest first.
    private(set) var recordings: [Recording] = []
    /// Where a recording's captions are, since Peel opened: being made,
    /// in, or why they couldn't be.
    private(set) var captions: [URL: String] = [:]

    /// The camera bubble is in the next recording.
    /// The longest a recording runs, in minutes, before it stops itself:
    /// one of `lengths`. Only so a forgotten one cannot fill the disk; how
    /// it is sent is the person's, Peel sending what fits (`Engine.sendLimit`).
    var longest: Int {
        didSet { UserDefaults.standard.set(longest, forKey: Self.longestKey) }
    }
    var cameraOn: Bool {
        didSet { UserDefaults.standard.set(cameraOn, forKey: Self.cameraKey) }
    }

    @ObservationIgnored private var recorder: ScreenRecorder?
    /// What Record records: the display picked, and its screen.
    @ObservationIgnored private var picked: (filter: SCContentFilter, screen: NSScreen?)?
    /// Identifies the active `.starting` attempt so cancelling ignores late callbacks.
    @ObservationIgnored private var startToken: UUID?
    @ObservationIgnored private var discarding = false
    /// The take being thrown away goes back to Ready, not away (`startOver`).
    @ObservationIgnored private var restarting = false
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private lazy var bubble = CameraBubblePanel()
    @ObservationIgnored private lazy var bar = RecordingBarPanel(controller: self)
    /// Why a recording stopped on its own, where the bar was: the dictation HUD's message.
    @ObservationIgnored private lazy var notice = DictationHUDPanel()
    @ObservationIgnored private let log = Logger(subsystem: "dev.peel.mac", category: "recording")

    private static let cameraKey = "recordingCamera"
    private static let longestKey = "recordingLongest"
    /// The choices for `longest`, in minutes, and the one it starts on.
    static let lengths = [5, 15, 30, 60]
    private static let defaultLongest = 30
    /// How near `longest` the bar counts down.
    private static let warning: TimeInterval = 60
    /// This long with nothing at all from the mic, not even its hiss, it is deaf.
    private static let deaf: TimeInterval = 2
    /// The longest captions wait for strut's fixer to load, over a whole
    /// recording: past strut's own 30 s of leaving a slow one out.
    private static let fixerWait: Duration = .seconds(45)

    private init() {
        cameraOn = UserDefaults.standard.object(forKey: Self.cameraKey) as? Bool ?? true
        let saved = UserDefaults.standard.integer(forKey: Self.longestKey)
        longest = Self.lengths.contains(saved) ? saved : Self.defaultLongest
    }

    /// Downloads, where the recordings go.
    static var folder: URL? {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    }

    // MARK: Recording

    /// Asks for what it needs and opens macOS's picker for a display; once
    /// one is picked, the camera bubble and the bar wait there for Record.
    func start() {
        guard phase == .idle, !Offscreen.refuses("screen recording") else { return }
        phase = .picking
        problem = nil
        Task {
            guard await Self.allowed(.audio, settings: "Privacy_Microphone") else {
                return fail(String(localized: "Peel can't use the microphone: turn it on in System Settings, then record again."))
            }
            let camera = cameraOn ? await Self.allowed(.video, settings: "Privacy_Camera") : false
            if cameraOn, !camera { problem = String(localized: "Recording without the camera: turn it on for Peel in System Settings.") }
            // Peel's own windows stay in the picture the picker hands back:
            // the bubble, and Peel itself when it is what you are showing.
            guard let filter = await ScreenShare.pick(.display, includePeel: true) else {
                phase = .idle
                return
            }
            let screen = ScreenShare.screen(of: filter) ?? NSScreen.main
            if camera, !bubble.show(on: screen) { problem = String(localized: "Recording without the camera: none was found.") }
            picked = (filter, screen)
            phase = .ready
            bar.show(on: screen)
        }
    }

    /// Starts recording the picked display, the bubble already in place.
    /// Keeps the bar in `.starting` until screen and live mic capture are
    /// genuinely writing into the file (`recordingReady`).
    func record() {
        guard phase == .ready, let picked else { return }
        phase = .starting
        elapsed = 0
        timeLeft = nil
        micNote = nil
        bar.refit()
        let token = UUID()
        startToken = token
        Task {
            do {
                let started = try await ScreenRecorder.start(
                    picked.filter,
                    ready: { self.recordingReady(token: token) },
                    ended: { url, error in self.ended(url, error) }
                )
                // Cancelled or ended already while starting.
                guard phase == .starting, startToken == token else {
                    await started.cancel()
                    return
                }
                recorder = started
                if started.isLive { recordingReady(token: token) }
            } catch {
                guard startToken == token else { return }
                putAway()
                log.error("recording did not start: \(String(describing: error), privacy: .public)")
                fail(String(localized: "The recording couldn't start."))
            }
        }
    }

    /// Screen and mic capture are now writing to disk: flip the bar to the red
    /// dot and start the elapsed timer.
    private func recordingReady(token: UUID) {
        guard phase == .starting, startToken == token, recorder != nil else { return }
        phase = .recording
        bar.refit()
        tick()
        let ticker = Timer(timeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { self.tick() }
        }
        // Common modes: it keeps time while the bubble is dragged or a menu is open.
        RunLoop.main.add(ticker, forMode: .common)
        self.ticker = ticker
    }

    /// Holds the recording: paused time is not in the file, and not counted
    /// toward `longest`.
    func pause() {
        guard phase == .recording, let recorder else { return }
        recorder.pause()
        phase = .paused
        elapsed = recorder.duration
        micNote = nil
        bar.refit()
    }

    func resume() {
        guard phase == .paused, let recorder else { return }
        recorder.resume()
        phase = .recording
        bar.refit()
    }

    /// Ends the recording and keeps it.
    func stop() {
        guard phase == .recording || phase == .paused, let recorder else { return }
        phase = .stopping
        putAway()
        Task { await recorder.stop() }
    }

    /// Ends the recording and throws it away; before Record or while starting,
    /// puts the bubble and the bar away.
    func discard() {
        endMenuOpen = false
        switch phase {
        case .ready:
            putAway()
            phase = .idle
        case .starting:
            let active = recorder
            recorder = nil
            putAway()
            phase = .idle
            if let active { Task { await active.cancel() } }
        case .recording, .paused:
            discarding = true
            stop()
        case .idle, .picking, .stopping:
            return
        }
    }

    /// Throws the take away and goes back to Ready on the same display, the
    /// bubble and the bar where they are, for another try (Tom, 2026-11-27).
    func startOver() {
        endMenuOpen = false
        guard phase == .recording || phase == .paused, let recorder else { return }
        discarding = true
        restarting = true
        phase = .stopping
        ticker?.invalidate()
        ticker = nil
        Task { await recorder.stop() }
    }

    /// The bar, the bubble and the clock, once the recording is over.
    private func putAway() {
        endMenuOpen = false
        startToken = nil
        picked = nil
        ticker?.invalidate()
        ticker = nil
        bar.orderOut(nil)
        bubble.hide()
    }

    private func tick() {
        guard let recorder, phase != .paused else { return }
        elapsed = recorder.duration
        let left = TimeInterval(longest * 60) - elapsed
        if left <= 0 {
            problem = String(localized: "The segment stopped at \(longest) minutes, your segment limit.")
            stop()
            notice.show(.message(String(localized: "Segment saved to Downloads. It stopped at \(longest) minutes")))
            return
        }
        let before = (timeLeft == nil, micNote)
        timeLeft = left <= Self.warning ? left : nil
        // Gone deaf (a headset's mic dropped): said, as the mic picked at
        // Record stays for the recording (`ScreenRecorder`).
        micNote = recorder.micSilence >= Self.deaf ? String(localized: "No sound from your mic") : nil
        if before != (timeLeft == nil, micNote) { bar.refit() }
    }

    /// The file at `url` is finished, or the recording failed (after `stop`,
    /// or macOS ending the capture, or as it started).
    private func ended(_ url: URL, _ error: (any Error)?) {
        startToken = nil
        let again = restarting && picked != nil
        restarting = false
        // macOS ended it, or it failed as Record started: nothing to stop.
        if phase != .idle, !again { putAway() }
        recorder = nil
        let discarded = discarding
        discarding = false
        if again {
            elapsed = 0
            timeLeft = nil
            micNote = nil
            phase = .ready
            bar.refit()
        } else {
            phase = .idle
        }
        if discarded {
            try? FileManager.default.removeItem(at: url)
            return
        }
        Task {
            // A failure that still left a whole file (the stop's error came
            // first) keeps it.
            if let error {
                log.error("recording failed: \(String(describing: error), privacy: .public)")
                guard (try? await AVURLAsset(url: url).load(.isPlayable)) == true else {
                    try? FileManager.default.removeItem(at: url)
                    problem = String(localized: "The segment couldn't be saved.")
                    return
                }
            }
            let name = RecordingCaptions.fileName(at: .now)
            do {
                let kept = try keep(url, as: name)
                refresh()
                await addCaptions(to: kept)
            } catch {
                // Never lost for want of Downloads: saved where the person picks.
                log.error("recording not kept in Downloads: \(String(describing: error), privacy: .public)")
                guard let target = FilePanels().saveLocation(named: name + ".mp4"), (try? FileManager.default.moveItem(at: url, to: target)) != nil else {
                    try? FileManager.default.removeItem(at: url)
                    problem = String(localized: "The segment couldn't be saved.")
                    return
                }
                problem = String(localized: "Saved where you chose, not in Downloads, so it isn't listed here.")
                await addCaptions(to: target)
            }
        }
    }

    /// Moves the finished file into the folder under `name`, numbered if
    /// that is taken (the hour a clock goes back).
    private func keep(_ url: URL, as name: String) throws -> URL {
        guard let folder = Self.folder else { throw CocoaError(.fileNoSuchFile) }
        for number in 1...99 {
            let target = folder.appendingPathComponent(number == 1 ? name : "\(name) \(number)").appendingPathExtension("mp4")
            guard !FileManager.default.fileExists(atPath: target.path) else { continue }
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// What a quit or crash mid-recording or mid-captions left in the temp
    /// folder: the screen and the microphone, never to be used. At launch.
    static func sweepLeftovers() {
        let temp = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? []
        for name in names where name.hasPrefix("peel-recording-") {
            try? FileManager.default.removeItem(at: temp.appendingPathComponent(name))
        }
    }

    // MARK: Captions

    /// The recording's words from Peel's strut, as captions in the file,
    /// then the file written whole with its index first, captions or not:
    /// a chat's player starts before the download ends.
    private func addCaptions(to video: URL) async {
        captions[video] = String(localized: "Adding captions…")
        let temp = FileManager.default.temporaryDirectory
        let wav = temp.appendingPathComponent("peel-recording-\(UUID().uuidString).wav")
        let pieces = temp.appendingPathComponent("peel-recording-\(UUID().uuidString)")
        let captioned = temp.appendingPathComponent("peel-recording-\(UUID().uuidString).mp4")
        defer {
            for leftover in [wav, pieces, captioned] { try? FileManager.default.removeItem(at: leftover) }
        }
        var cues: [CaptionCue] = []
        var status: String
        do {
            let duration = try await RecordingMedia.extractAudio(from: video, to: wav)
            try FileManager.default.createDirectory(at: pieces, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            // A dictation's length at a time, cut at pauses, so strut's fixer has
            // time to apply the vocabulary; each piece's times moved to the recording's.
            let dictation = DictationController.shared
            var words: [TimedWord] = []
            var waited = Duration.zero
            for piece in try await RecordingMedia.pieces(of: wav, in: pieces) {
                var reply = try await dictation.speech.words(piece.url)
                // A fixer loading misses its time, and strut leaves it out for a
                // while after: the piece again once it is up, as long as is fair.
                while !reply.fixed, !reply.words.isEmpty, dictation.models.hasActiveFixer, waited < Self.fixerWait {
                    try await Task.sleep(for: .seconds(3))
                    waited += .seconds(3)
                    reply = try await dictation.speech.words(piece.url)
                }
                words += reply.words.map { TimedWord(text: $0.text, start: $0.start + piece.start) }
            }
            cues = RecordingCaptions.cues(from: words, duration: duration)
            status = words.isEmpty ? String(localized: "No speech was heard") : String(localized: "Captioned")
        } catch let failure as StrutSpeech.Failure {
            status = String(localized: "No captions: \(String(describing: failure))")
        } catch {
            log.error("captions failed: \(String(describing: error), privacy: .public)")
            status = String(localized: "No captions: they couldn't be made")
        }
        do {
            try await RecordingMedia.addCaptions(cues, to: video, writingTo: captioned)
            _ = try FileManager.default.replaceItemAt(video, withItemAt: captioned)
        } catch {
            // The recording as written still plays, only not before it is all downloaded.
            log.error("recording not rewritten: \(String(describing: error), privacy: .public)")
            if !cues.isEmpty { status = String(localized: "No captions: they couldn't be made") }
        }
        captions[video] = status
        refresh()
    }

    // MARK: The folder

    /// Reads what is in the folder.
    func refresh() {
        guard let folder = Self.folder else { return }
        // Names only, then Peel's own by their name: Downloads can hold thousands.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        recordings = names.filter { $0.hasPrefix("Peel ") && RecordingCaptions.isRecordingName($0) }.compactMap { name in
            let url = folder.appendingPathComponent(name)
            // A plain file only: a link planted under a recording's name is
            // not one, and dragged into a chat would send what it points to.
            guard let values = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return Recording(url: url, created: values.creationDate ?? .distantPast, bytes: values.fileSize ?? 0)
        }
        .sorted { $0.created > $1.created }
    }

    func showInFinder(_ recording: Recording) {
        FilePanels().reveal(recording.url)
    }

    /// Moves a recording to the Trash, where it can still be put back, and
    /// reads the folder again so it leaves the column.
    func moveToTrash(_ recording: Recording) throws {
        try FileManager.default.trashItem(at: recording.url, resultingItemURL: nil)
        captions[recording.url] = nil
        refresh()
    }

    // MARK: Helpers

    private func fail(_ why: String) {
        phase = .idle
        problem = why
    }

    /// Whether `media` may be used, asking the first time; refused before,
    /// its pane of System Settings opens, as dictation's does.
    private static func allowed(_ media: AVMediaType, settings pane: String) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: media) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: media)
        default:
            DictationController.shared.permissions.open(pane)
            return false
        }
    }
}
