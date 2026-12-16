import AVFoundation
import CoreMedia
import os
@preconcurrency import ScreenCaptureKit
import Synchronization
import PeelUI

/// A display, its cursor and the microphone, written to an MP4 by Peel's
/// own writer (`RecordingMedia.recordingWriter`, docs/recording.md). The
/// display comes from macOS's picker (`ScreenShare.pick`), so Peel holds no
/// standing Screen Recording permission. Peel's own windows are in it, as
/// anything else on the display is (a recording of Peel itself); only the
/// recording's bar never is.
///
/// The mic is the default input at Record, for the whole recording. A mic
/// that drops mid-recording is only noticed (`micSilence`).
@MainActor
final class ScreenRecorder {
    private let url: URL
    private let stream: SCStream
    private let delegate: RecorderDelegate

    /// The longest side recorded: sharp text, a file that fits an attachment.
    private static let maxSide: CGFloat = 1920
    private static let fps: Int32 = 30

    private init(url: URL, stream: SCStream, delegate: RecorderDelegate) {
        self.url = url
        self.stream = stream
        self.delegate = delegate
    }

    /// Starts recording `filter` into a temporary MP4. `ready` runs once when
    /// the file actually begins writing (first screen frame and live mic
    /// audio, or after the mic startup fallback). `ended` runs once, with the
    /// file and the failure if there was one, when the file is finished or the
    /// recording failed: after `stop()`, or when macOS ended the capture (the
    /// menu bar's Stop, the display going away). Either can come before this
    /// returns.
    static func start(
        _ filter: SCContentFilter,
        ready: @escaping @MainActor () -> Void,
        ended: @escaping @MainActor (URL, (any Error)?) -> Void
    ) async throws -> ScreenRecorder {
        let configuration = SCStreamConfiguration.fitting(filter, maxSide: maxSide, fps: fps)
        // The input itself, as dictation learned: one following the default
        // can be left deaf by a call's voice processing.
        let mic = AVCaptureDevice.default(for: .audio)?.uniqueID
        configuration.captureMicrophone = mic != nil
        configuration.microphoneCaptureDeviceID = mic

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("peel-recording-\(UUID().uuidString).mp4")
        let file = try RecordingMedia.recordingWriter(at: url, width: configuration.width, height: configuration.height)
        let delegate = RecorderDelegate(
            writer: file.writer,
            video: file.video,
            audio: file.audio,
            expectsMic: mic != nil,
            ready: { Task { @MainActor in ready() } },
            ended: { error in Task { @MainActor in ended(url, error) } }
        )
        let stream = SCStream(filter: filter, configuration: configuration, delegate: delegate)
        do {
            guard file.writer.startWriting() else { throw file.writer.error ?? RecordingMedia.Failure.unwritable }
            // No mic on this Mac: the writer would otherwise hold the
            // picture back waiting for sound.
            if mic == nil { file.audio.markAsFinished() }
            try stream.addStreamOutput(delegate, type: .screen, sampleHandlerQueue: delegate.queue)
            try stream.addStreamOutput(delegate, type: .microphone, sampleHandlerQueue: delegate.queue)
            try await stream.startCapture()
        } catch {
            // Nothing for `ended` to report: this throws instead.
            delegate.abandon()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        if mic != nil { delegate.armMicTimeout() }
        return ScreenRecorder(url: url, stream: stream, delegate: delegate)
    }

    /// True once the writer session has started and capture is live.
    var isLive: Bool { delegate.isLive }

    var duration: TimeInterval { delegate.duration }

    /// Stops writing, the capture left running so Resume is instant: nothing
    /// said or shown goes in the file until `resume`.
    func pause() { delegate.pause() }

    /// Writes again, the file carrying straight on from where it paused.
    func resume() { delegate.resume() }

    /// How long the mic has sent nothing but zeros: a live mic always
    /// hears something, so this is a mic gone, not a quiet room.
    var micSilence: TimeInterval { delegate.micSilence }

    /// Ends the recording; `ended` follows once the file is finished.
    func stop() async {
        // Already stopped (macOS's Stop came first) is no failure: what was
        // written is finished either way.
        try? await stream.stopCapture()
        delegate.finish(nil)
    }

    /// Aborts a starting capture and removes any temporary file without
    /// firing `ready` or `ended`.
    func cancel() async {
        delegate.suppressCallbacks()
        try? await stream.stopCapture()
        await delegate.cancelWriter()
        try? FileManager.default.removeItem(at: url)
    }
}

/// The stream's delegate, writing its frames and sound, on its queue.
private final class RecorderDelegate: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "peel.screen-recording")
    // The writer, inputs, timer and pending buffers are only touched on `queue`.
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput
    private let hasMic: Bool
    private let ready: @Sendable () -> Void
    private let ended: @Sendable ((any Error)?) -> Void
    /// The screen as a pause left it: a still screen sends no new frame, so
    /// without this the file would show what was there before the pause.
    private var held: CMSampleBuffer?
    /// Latest complete screen frame held while waiting for live mic audio.
    private var pendingFrame: CMSampleBuffer?
    private var pendingFrameWall: ContinuousClock.Instant?
    /// Recent live mic buffers held if audio arrives before the first screen frame.
    private var pendingAudio: [CMSampleBuffer] = []
    private var micTimer: DispatchWorkItem?
    private let log = Logger(subsystem: "dev.peel.mac", category: "recording")

    private struct State {
        var done = false
        /// Gates the writer session until both picture and live mic are ready.
        var start: RecordingStart
        var latest: CMTime?
        var latestObserved: CMTime?
        var micSeen = false
        var pauses = RecordingPauses()
    }
    private let state: Mutex<State>
    /// When the mic last sent anything but zeros.
    private let lastSound = Mutex(ContinuousClock.now)

    private static let maxPendingAudio = 64

    init(
        writer: AVAssetWriter,
        video: AVAssetWriterInput,
        audio: AVAssetWriterInput,
        expectsMic: Bool,
        ready: @escaping @Sendable () -> Void,
        ended: @escaping @Sendable ((any Error)?) -> Void
    ) {
        self.writer = writer
        self.video = video
        self.audio = audio
        self.hasMic = expectsMic
        self.ready = ready
        self.ended = ended
        self.state = Mutex(State(start: RecordingStart(expectsMic: expectsMic)))
    }

    var isLive: Bool {
        state.withLock { !$0.done && $0.start.started }
    }

    var duration: TimeInterval {
        state.withLock { state in
            guard let start = state.start.sessionStart, let latest = state.latest else { return 0 }
            return max(0, (latest - start).seconds)
        }
    }

    func pause() { state.withLock { $0.pauses.pause() } }

    func resume() { state.withLock { $0.pauses.resume() } }

    var micSilence: TimeInterval {
        guard hasMic else { return 0 }
        let quiet = lastSound.withLock { $0 }.duration(to: .now).components
        return Double(quiet.seconds) + Double(quiet.attoseconds) / 1e18
    }

    /// True the first time only: whoever claims it ends the file.
    private func claim() -> Bool {
        state.withLock { state in
            defer { state.done = true }
            return !state.done
        }
    }

    /// Marks the delegate finished synchronously so no later callback fires.
    func suppressCallbacks() {
        _ = claim()
    }

    /// The capture failed to start: the writer let go, nothing reported.
    func abandon() {
        let claimed = claim()
        queue.async { [self] in
            clearPending()
            if claimed, writer.status == .writing { writer.cancelWriting() }
        }
    }

    /// Cancels the writer cleanly on `queue` after stopping the stream.
    func cancelWriter() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                _ = claim()
                clearPending()
                if writer.status == .writing { writer.cancelWriting() }
                done.resume()
            }
        }
    }

    /// Falls back to starting video-only if no live mic audio arrives in time.
    func armMicTimeout() {
        queue.async { [self] in
            let liveOrDone = state.withLock { $0.done || $0.start.started }
            guard !liveOrDone else { return }
            let work = DispatchWorkItem { [weak self] in self?.micTimedOut() }
            micTimer = work
            queue.asyncAfter(deadline: .now() + RecordingStart.micTimeout, execute: work)
        }
    }

    private func clearPending() {
        micTimer?.cancel()
        micTimer = nil
        held = nil
        pendingFrame = nil
        pendingFrameWall = nil
        pendingAudio = []
    }

    private func micTimedOut() {
        micTimer = nil
        let fallback: CMTime? = {
            if let pendingFrame, let wall = pendingFrameWall {
                let elapsed = wall.duration(to: .now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                let frameTime = pendingFrame.presentationTimeStamp
                let projected = frameTime + CMTime(seconds: max(0, seconds), preferredTimescale: 600)
                return state.withLock { max($0.latestObserved ?? projected, projected) }
            }
            return state.withLock { $0.latestObserved }
        }()
        let action = state.withLock { state -> RecordingStart.Action? in
            guard !state.done else { return nil }
            guard let action = state.start.allowWithoutMic(at: fallback) else { return nil }
            if case .begin(let sessionStart, _, _, _) = action {
                state.latest = sessionStart
            }
            return action
        }
        guard case .begin(let sessionStart, let emitHeldFrame, _, _) = action else { return }
        log.info("recording mic warmup timed out after \(RecordingStart.micTimeout, privacy: .public) s; starting without mic audio yet")
        beginSession(at: sessionStart, emitHeldFrame: emitHeldFrame, flushHeldAudio: false, currentVideo: nil, currentAudio: nil)
        if writer.status == .failed {
            log.error("recording writer failed: \(String(describing: self.writer.error), privacy: .public)")
            finish(writer.error)
        }
    }

    private func beginSession(
        at sessionStart: CMTime,
        emitHeldFrame: Bool,
        flushHeldAudio: Bool,
        currentVideo: CMSampleBuffer?,
        currentAudio: CMSampleBuffer?
    ) {
        micTimer?.cancel()
        micTimer = nil
        writer.startSession(atSourceTime: sessionStart)
        let heldFrame = pendingFrame
        pendingFrame = nil
        pendingFrameWall = nil
        let bufferedAudio = pendingAudio
        pendingAudio = []

        if emitHeldFrame, let heldFrame, video.isReadyForMoreMediaData,
           let moved = RecordingMedia.shifted(heldFrame, by: sessionStart - heldFrame.presentationTimeStamp) {
            video.append(moved)
        }
        if let currentVideo, video.isReadyForMoreMediaData {
            video.append(currentVideo)
        }
        if flushHeldAudio {
            for sample in bufferedAudio {
                let pts = sample.presentationTimeStamp
                let accepted = state.withLock { state -> Bool in
                    guard !state.done else { return false }
                    return state.start.acceptFlushedAudio(at: pts)
                }
                if accepted, audio.isReadyForMoreMediaData {
                    audio.append(sample)
                    state.withLock {
                        $0.latest = max($0.latest ?? pts, pts)
                        if !$0.micSeen {
                            $0.micSeen = true
                            log.info("recording clocks: first frame \(sessionStart.seconds, privacy: .public) s, first mic \(pts.seconds, privacy: .public) s")
                        }
                    }
                }
            }
        }
        if let currentAudio, audio.isReadyForMoreMediaData {
            audio.append(currentAudio)
        }
        if state.withLock({ !$0.done }) { ready() }
    }

    /// Once only: the file finished with what was written, then `ended`,
    /// with `error` if the capture failed but the file is whole.
    func finish(_ error: (any Error)?) {
        queue.async { [self] in
            guard claim() else { return }
            clearPending()
            let (start, latest) = state.withLock { ($0.start.sessionStart, $0.latest) }
            guard let start else {
                // Not one frame: no file.
                if writer.status == .writing { writer.cancelWriting() }
                return ended(error ?? RecordingMedia.Failure.unwritable)
            }
            video.markAsFinished()
            audio.markAsFinished()
            writer.endSession(atSourceTime: max(start, latest ?? start))
            writer.finishWriting { [self] in
                ended(writer.status == .completed ? nil : writer.error ?? error ?? RecordingMedia.Failure.unwritable)
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        let arrived = sampleBuffer.presentationTimeStamp
        guard arrived.isValid else { return }
        let hasSound = type == .microphone ? hear(sampleBuffer) : false
        // A frame unchanged since the last (`idle`) has no picture, but its
        // time still counts.
        let complete = type == .screen && Self.status(of: sampleBuffer) == .complete
        let (placed, done, begun) = state.withLock { state -> ((time: CMTime, rejoined: Bool)?, Bool, Bool) in
            guard !state.done else { return (nil, true, false) }
            state.latestObserved = max(state.latestObserved ?? arrived, arrived)
            guard state.start.started else { return ((arrived, false), false, false) }
            return (state.pauses.fileTime(of: arrived, after: state.latest), false, true)
        }
        guard let placed else {
            if complete, !done { held = sampleBuffer }
            return
        }
        if placed.rejoined {
            let frame = held
            held = nil
            if !complete, let frame, begun, video.isReadyForMoreMediaData,
               let moved = RecordingMedia.shifted(frame, by: placed.time - frame.presentationTimeStamp) {
                video.append(moved)
                state.withLock {
                    $0.start.noteEmittedVideo(at: placed.time)
                    $0.latest = max($0.latest ?? placed.time, placed.time)
                }
            }
        }
        let time = placed.time
        switch type {
        case .screen:
            let action = state.withLock { state -> RecordingStart.Action in
                guard !state.done else { return .drop }
                let action = state.start.screen(at: time, complete: complete)
                if state.start.started { state.latest = max(state.latest ?? time, time) }
                return action
            }
            switch action {
            case .holdFrame:
                pendingFrame = sampleBuffer
                pendingFrameWall = .now
            case .begin(let sessionStart, let emitHeldFrame, let flushHeldAudio, let appendCurrent):
                beginSession(
                    at: sessionStart, emitHeldFrame: emitHeldFrame, flushHeldAudio: flushHeldAudio,
                    currentVideo: appendCurrent ? sampleBuffer : nil, currentAudio: nil
                )
            case .append:
                if video.isReadyForMoreMediaData, let sample = RecordingMedia.shifted(sampleBuffer, by: time - arrived) {
                    video.append(sample)
                }
            case .holdAudio, .drop:
                break
            }
        case .microphone:
            let action = state.withLock { state -> RecordingStart.Action in
                guard !state.done else { return .drop }
                let action = state.start.microphone(at: time, hasSound: hasSound)
                if state.start.started {
                    state.latest = max(state.latest ?? time, time)
                    // The mic and the frames on one clock, or the voice drifts
                    // off the picture: the first of each, for checking.
                    if !state.micSeen, let start = state.start.sessionStart {
                        state.micSeen = true
                        log.info("recording clocks: first frame \(start.seconds, privacy: .public) s, first mic \(time.seconds, privacy: .public) s")
                    }
                }
                return action
            }
            switch action {
            case .holdAudio:
                if pendingAudio.count >= Self.maxPendingAudio { pendingAudio.removeFirst() }
                pendingAudio.append(sampleBuffer)
            case .begin(let sessionStart, let emitHeldFrame, let flushHeldAudio, let appendCurrent):
                beginSession(
                    at: sessionStart, emitHeldFrame: emitHeldFrame, flushHeldAudio: flushHeldAudio,
                    currentVideo: nil, currentAudio: appendCurrent ? sampleBuffer : nil
                )
            case .append:
                if audio.isReadyForMoreMediaData, let sample = RecordingMedia.shifted(sampleBuffer, by: time - arrived) {
                    audio.append(sample)
                }
            case .holdFrame, .drop:
                break
            }
        default:
            return
        }
        if writer.status == .failed {
            // The disk filled, or the encoder gave up: the capture ended,
            // keeping what the fragments hold.
            log.error("recording writer failed: \(String(describing: self.writer.error), privacy: .public)")
            stream.stopCapture { _ in }
            finish(writer.error)
        }
    }

    private static func status(of sample: CMSampleBuffer) -> SCFrameStatus? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int else { return nil }
        return SCFrameStatus(rawValue: raw)
    }

    /// The mic's sound read for whether it is there at all.
    private func hear(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return false }
        let total = CMBlockBufferGetDataLength(block)
        var offset = 0
        while offset < total {
            var length = 0
            var bytes: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(
                block, atOffset: offset, lengthAtOffsetOut: &length, totalLengthOut: nil, dataPointerOut: &bytes
            ) == noErr, let bytes, length > 0 else { break }
            // Zero is zero in every sample format.
            if UnsafeRawBufferPointer(start: bytes, count: length).contains(where: { $0 != 0 }) {
                lastSound.withLock { $0 = .now }
                return true
            }
            offset += length
        }
        return false
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        // macOS ended the capture (the menu bar's Stop, the display gone):
        // what was written is kept.
        finish(error)
    }
}
