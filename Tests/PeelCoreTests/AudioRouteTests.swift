import Testing
@testable import PeelCore

/// A device change moves the call's microphone and speaker only when the
/// device itself changed (`AudioRoute`), not on a headset's profile switch.
struct AudioRouteTests {
    private let mac = "BuiltInMicrophoneDevice"
    private let macSpeakers = "BuiltInSpeakerDevice"
    private let pods = "AA-BB-CC:input"
    private let podsOut = "AA-BB-CC:output"

    private var hfp: AudioRouteSnapshot {
        AudioRouteSnapshot(defaultInput: pods, defaultOutput: podsOut, inputs: [mac, pods], outputs: [macSpeakers, podsOut])
    }
    private var a2dp: AudioRouteSnapshot {
        AudioRouteSnapshot(defaultInput: mac, defaultOutput: podsOut, inputs: [mac], outputs: [macSpeakers, podsOut])
    }
    private var macOnly: AudioRouteSnapshot {
        AudioRouteSnapshot(defaultInput: mac, defaultOutput: macSpeakers, inputs: [mac], outputs: [macSpeakers])
    }

    @Test func airPodsModeSwitchOnDefaultKeepsBoth() {
        var gap = hfp
        gap.inputs.remove(pods)
        gap.defaultInput = nil
        #expect(AudioRoute.micAction(picked: nil, before: hfp, after: gap) == .keep(.noDefaultYet))
        #expect(AudioRoute.speakerAction(picked: nil, before: hfp, after: gap) == .keep(.sameDevice))
        var unchanged = gap
        unchanged.defaultInput = pods
        #expect(AudioRoute.micAction(picked: nil, before: hfp, after: unchanged) == .keep(.sameDevice))
    }

    @Test func defaultMissingForAMomentDoesNotRepointOnReturn() {
        var gap = hfp
        gap.inputs.remove(pods)
        gap.outputs.remove(podsOut)
        gap.defaultInput = nil
        gap.defaultOutput = nil
        #expect(AudioRoute.micAction(picked: nil, before: hfp, after: gap) == .keep(.noDefaultYet))
        #expect(AudioRoute.speakerAction(picked: nil, before: hfp, after: gap) == .keep(.noDefaultYet))
        let remembered = AudioRoute.carried(from: hfp, to: gap)
        #expect(remembered.defaultInput == pods)
        #expect(remembered.defaultOutput == podsOut)
        let back = AudioRoute.carried(from: remembered, to: hfp)
        #expect(AudioRoute.micAction(picked: nil, before: remembered, after: hfp) == .keep(.sameDevice))
        #expect(AudioRoute.speakerAction(picked: nil, before: remembered, after: hfp) == .keep(.sameDevice))
        #expect(back == hfp)
    }

    @Test func carriedKeepsAPresentDefaultAsIs() {
        #expect(AudioRoute.carried(from: hfp, to: macOnly) == macOnly)
    }

    @Test func sampleRateOnlyChangeKeeps() {
        #expect(AudioRoute.micAction(picked: nil, before: hfp, after: hfp) == .keep(.sameDevice))
        #expect(AudioRoute.speakerAction(picked: nil, before: hfp, after: hfp) == .keep(.sameDevice))
    }

    @Test func unrelatedDeviceAddedKeeps() {
        var after = macOnly
        after.inputs.insert("ZoomAudioDevice")
        after.outputs.insert("ZoomAudioDevice")
        #expect(AudioRoute.micAction(picked: nil, before: macOnly, after: after) == .keep(.sameDevice))
        #expect(AudioRoute.speakerAction(picked: nil, before: macOnly, after: after) == .keep(.sameDevice))
    }

    @Test func unrelatedDeviceRemovedKeeps() {
        var before = macOnly
        before.inputs.insert("ZoomAudioDevice")
        before.outputs.insert("ZoomAudioDevice")
        #expect(AudioRoute.micAction(picked: nil, before: before, after: macOnly) == .keep(.sameDevice))
        #expect(AudioRoute.speakerAction(picked: nil, before: before, after: macOnly) == .keep(.sameDevice))
    }

    @Test func pickedAirPodsMicWithOnlyTheOutputLeftKeeps() {
        #expect(AudioRoute.micAction(picked: pods, before: hfp, after: a2dp) == .keep(.pickedStillPresent))
        #expect(AudioRoute.speakerAction(picked: podsOut, before: hfp, after: a2dp) == .keep(.pickedStillPresent))
    }

    @Test func pickedDeviceRemovedFallsBack() {
        #expect(AudioRoute.micAction(picked: pods, before: hfp, after: macOnly) == .fallBack(gone: pods))
        #expect(AudioRoute.speakerAction(picked: podsOut, before: hfp, after: macOnly) == .fallBack(gone: podsOut))
    }

    @Test func defaultMovingToAnotherDeviceFollows() {
        let before = macOnly
        let after = AudioRouteSnapshot(defaultInput: pods, defaultOutput: podsOut, inputs: [mac, pods], outputs: [macSpeakers, podsOut])
        #expect(AudioRoute.micAction(picked: nil, before: before, after: after) == .follow(to: pods))
        #expect(AudioRoute.speakerAction(picked: nil, before: before, after: after) == .follow(to: podsOut))
    }

    @Test func followsWhenThereWasNoDefaultBefore() {
        var before = macOnly
        before.defaultInput = nil
        #expect(AudioRoute.micAction(picked: nil, before: before, after: macOnly) == .follow(to: mac))
    }

    @Test func defaultMovingWhileAPickedDeviceIsPresentKeeps() {
        #expect(AudioRoute.micAction(picked: mac, before: macOnly, after: hfp) == .keep(.pickedStillPresent))
        #expect(AudioRoute.speakerAction(picked: macSpeakers, before: macOnly, after: hfp) == .keep(.pickedStillPresent))
    }

    @Test func physicalKeyStripsTheSuffixOnly() {
        #expect(AudioRoute.physicalKey("AA-BB-CC:input") == "AA-BB-CC")
        #expect(AudioRoute.physicalKey("AA-BB-CC:output") == "AA-BB-CC")
        #expect(AudioRoute.physicalKey("AA-BB-CC:INPUT") == "AA-BB-CC")
        #expect(AudioRoute.physicalKey("BuiltInMicrophoneDevice") == "BuiltInMicrophoneDevice")
        #expect(AudioRoute.physicalKey("a:input:b") == "a:input:b")
    }
}

@Suite struct AudioRouteBounceTests {
    @Test func bounceOfAPickIsDetected() {
        #expect(AudioRoute.bounced(picked: "AA:BB:input", lost: ["AA:BB"]))
        #expect(!AudioRoute.bounced(picked: "AA:BB:input", lost: ["CC"]))
    }

    /// Following the system default, WebRTC rebinds by itself: nothing to do.
    @Test func noPickNeverBounces() {
        #expect(!AudioRoute.bounced(picked: nil, lost: ["AA:BB"]))
    }

    @Test func profileSwitchLosesNothing() {
        let hfp = AudioRouteSnapshot(inputs: ["AA:BB:input", "Mac"], outputs: ["AA:BB:output"])
        let a2dp = AudioRouteSnapshot(inputs: ["Mac"], outputs: ["AA:BB:output"])
        #expect(AudioRoute.lost(from: hfp, to: a2dp).isEmpty)
    }

    @Test func removalLosesTheHeadset() {
        let hfp = AudioRouteSnapshot(inputs: ["AA:BB:input", "Mac"], outputs: ["AA:BB:output", "Speakers"])
        let mac = AudioRouteSnapshot(inputs: ["Mac"], outputs: ["Speakers"])
        #expect(AudioRoute.lost(from: hfp, to: mac) == ["AA:BB"])
    }
}
