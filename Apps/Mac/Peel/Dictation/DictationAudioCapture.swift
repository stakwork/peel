import AVFoundation
import CoreAudio
import Foundation
import os
import PeelUI

/// The microphone, as 16 kHz mono PCM16 into a temporary WAV file. It runs
/// only while the hotkey is down or a recording goes on, so the mic
/// indicator (and a Bluetooth headset's call mode) is on only then. Used
/// from the main thread; the audio thread only touches `lock`ed state.
///
/// An engine stays on the input it started with, so when the input changes
/// (AirPods connect, another mic is chosen) a new one is made: on macOS's
/// word that the default input changed and on the engine's that its
/// configuration did. Each press starts a new engine, so none is left deaf
/// on an input that went away while dictation was idle. An engine can also go
/// deaf with no notice at all (AirPods dropping their voice link a few
/// seconds after the mic opens: buffers of zeros, or none): `checkDeaf`.
final class DictationAudioCapture: @unchecked Sendable {
    enum Failure: Error { case permissionDenied, noInput, formatUnavailable }

    /// 0…1 for each buffer while recording, on the audio thread.
    var onLevel: (@Sendable (Float) -> Void)?
    /// The microphone stopped working, on the main thread.
    var onProblem: (@Sendable (String) -> Void)?

    private var engine = AVAudioEngine()
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var writer: WAVFileWriter?
    private var observer: (any NSObjectProtocol)?
    private var inputListener: AudioObjectPropertyListenerBlock?
    private var pendingRebuild: DispatchWorkItem?
    /// New engines made by `checkDeaf` since `start`.
    private var deafRebuilds = 0
    private let log = Logger(subsystem: "dev.peel.mac", category: "dictation")
    /// The input the engine was made on.
    private var device: AudioDeviceID?
    /// When the input last delivered sound, anything but zeros
    /// (`systemUptime`), under `lock`.
    private var lastAudio: TimeInterval = 0
    private(set) var isRunning = false

    /// Buffers come every 100–250 ms, and a live mic always hears its own
    /// hiss: this long with no buffer, or only zeros, the engine is deaf.
    /// Long enough for a Bluetooth headset to finish switching profile.
    private static let quietAfter: TimeInterval = 2
    /// New engines for a deaf mic per press: a mic that only ever sends
    /// zeros (a virtual input with nothing routed) is not remade forever.
    private static let deafTries = 2
    /// Device changes come in bursts (a Bluetooth headset switches profile as
    /// its mic opens): one new engine for the burst.
    private static let settle: TimeInterval = 0.25

    private static var defaultInput: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: DictationDefaults.sampleRate, channels: 1, interleaved: true
    )

    /// Starts the engine. Throws without permission.
    func start() throws {
        guard !isRunning else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw Failure.permissionDenied }
        try install()
        var address = Self.defaultInput
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.rebuildSoon() }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        inputListener = listener
        isRunning = true
        deafRebuilds = 0
    }

    /// A new engine if this one has gone deaf without notice; on the main
    /// thread, from the controller's tick while the mic is on. A try that
    /// fails (the headset mid-switch) waits as long again for the next.
    func checkDeaf() {
        guard isRunning, deafRebuilds < Self.deafTries else { return }
        let quiet = quietFor
        guard quiet > Self.quietAfter else { return }
        deafRebuilds += 1
        log.info("dictation mic silent for \(quiet, format: .fixed(precision: 1), privacy: .public) s: new engine")
        tearDown()
        do {
            try install()
        } catch {
            lock.withLock { lastAudio = ProcessInfo.processInfo.systemUptime }
            guard deafRebuilds == Self.deafTries else { return }
            stop()
            onProblem?(String(localized: "The microphone is not available"))
        }
    }

    func stop() {
        guard isRunning else { return }
        if let inputListener {
            var address = Self.defaultInput
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, inputListener)
        }
        inputListener = nil
        tearDown()
        isRunning = false
        lock.withLock {
            writer?.discard()
            writer = nil
        }
    }

    /// Starts a file; what the engine hears next goes into it.
    func beginRecording() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("peel-dictation-\(UUID().uuidString).wav")
        let new = try WAVFileWriter(url: url)
        lock.withLock {
            guard writer == nil else { new.discard(); return }
            writer = new
        }
    }

    /// The finished file and its length; nil if nothing was being recorded.
    func finishRecording() -> (url: URL, duration: TimeInterval)? {
        guard let finished = takeWriter() else { return nil }
        do {
            try finished.finish()
            return (finished.url, finished.duration)
        } catch {
            finished.discard()
            return nil
        }
    }

    /// Throws the recording away, file and all.
    func discardRecording() {
        takeWriter()?.discard()
    }

    private func takeWriter() -> WAVFileWriter? {
        lock.withLock {
            defer { writer = nil }
            return writer
        }
    }

    // MARK: - Engine

    /// A new engine on the current default input, its tap filling the
    /// recording under way.
    ///
    /// Set to the device itself: an engine that follows the default opens the
    /// app's default-device aggregate, which a call's voice processing can
    /// leave deaf until Peel is relaunched (docs/dictation.md, 2026-10-28).
    private func install() throws {
        guard var id = Self.currentInput() else { throw Failure.noInput }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        guard let unit = input.audioUnit, AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &id, UInt32(MemoryLayout<AudioDeviceID>.size)
        ) == noErr else { throw Failure.noInput }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw Failure.noInput }
        guard let outputFormat, let converter = AVAudioConverter(from: format, to: outputFormat) else {
            throw Failure.formatUnavailable
        }
        lock.withLock {
            self.converter = converter
            // A new engine has a moment before its first buffer.
            lastAudio = ProcessInfo.processInfo.systemUptime
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        engine.prepare()
        try engine.start()
        log.info("dictation engine on input \(id, privacy: .public), \(format.sampleRate, privacy: .public) Hz \(format.channelCount, privacy: .public) ch")
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.rebuildSoon() }
        self.engine = engine
        device = id
    }

    private func tearDown() {
        pendingRebuild?.cancel()
        pendingRebuild = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// How long since the input last sent sound.
    private var quietFor: TimeInterval {
        lock.withLock { ProcessInfo.processInfo.systemUptime - lastAudio }
    }

    private var isQuiet: Bool { quietFor > Self.quietAfter }

    /// macOS's default input now.
    private static func currentInput() -> AudioDeviceID? {
        var address = defaultInput
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return status == noErr && id != 0 ? id : nil
    }

    /// The input or its format changed: a new engine once the burst settles.
    private func rebuildSoon() {
        guard isRunning else { return }
        pendingRebuild?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.rebuild() }
        pendingRebuild = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle, execute: work)
    }

    /// The old engine out, a new one on today's input; a recording goes on.
    private func rebuild() {
        guard isRunning else { return }
        // Still running on the same input (an output changed, or the notice
        // named the device it already has): nothing to do.
        if engine.isRunning, device == Self.currentInput(), !isQuiet { return }
        tearDown()
        do {
            try install()
        } catch {
            stop()
            onProblem?(String(localized: "The microphone is not available"))
        }
    }

    /// On the audio thread.
    private func process(_ buffer: AVAudioPCMBuffer) {
        // Read from what the input sent, before the converter, which turns a
        // call's near-silent voice-processed channels into zeros.
        let heard = Self.hasSound(buffer)
        guard let outputFormat else { return }
        let converter = lock.withLock { self.converter }
        guard let converter else { return }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let input = buffer
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, error == nil, out.frameLength > 0, let channel = out.int16ChannelData else { return }
        let samples = Array(UnsafeBufferPointer(start: channel[0], count: Int(out.frameLength)))
        let recording = lock.withLock {
            if heard { lastAudio = ProcessInfo.processInfo.systemUptime }
            guard let writer else { return false }
            do { try writer.append(samples) } catch { self.writer = nil; writer.discard() }
            return true
        }
        // Only a recording shows a meter.
        if recording { onLevel?(PCM16.level(of: samples)) }
    }

    /// Anything but zeros: a mic gone sends zeros, a quiet room its hiss.
    private static func hasSound(_ buffer: AVAudioPCMBuffer) -> Bool {
        UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList).contains { channel in
            guard let data = channel.mData else { return false }
            return UnsafeRawBufferPointer(start: data, count: Int(channel.mDataByteSize)).contains { $0 != 0 }
        }
    }
}
