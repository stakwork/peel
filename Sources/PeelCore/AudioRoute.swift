import Foundation

/// The audio devices the system lists at one moment, by device UID, and the
/// UIDs of its real default input and output. The system-default pseudo
/// entry is not in the sets.
public struct AudioRouteSnapshot: Equatable, Sendable {
    public var defaultInput: String?
    public var defaultOutput: String?
    public var inputs: Set<String>
    public var outputs: Set<String>

    public init(defaultInput: String? = nil, defaultOutput: String? = nil, inputs: Set<String> = [], outputs: Set<String> = []) {
        self.defaultInput = defaultInput
        self.defaultOutput = defaultOutput
        self.inputs = inputs
        self.outputs = outputs
    }
}

/// What the call does with its microphone or speaker after a device change.
public enum MicAction: Equatable, Sendable {
    /// Why the device in use stays as it is.
    public enum KeepReason: String, Sendable {
        case sameDevice
        case pickedStillPresent
        case noDefaultYet
    }

    /// Leave the engine and the track alone.
    case keep(KeepReason)
    /// Switch to the system default, which is now another device.
    case follow(to: String)
    /// The device the person picked is gone: switch to the system default.
    case fallBack(gone: String)
}

/// Decides what a device change asks of the call, from device identity alone.
/// A Bluetooth headset changes profile when the microphone starts or stops
/// (its input appears and disappears, the sample rate changes), which looks
/// like a change of devices but is the same physical device.
public enum AudioRoute {
    /// The physical device a UID belongs to. macOS lists a Bluetooth headset
    /// as `<address>:input` and `<address>:output` (the input only in the
    /// call profile), so a trailing `:input` or `:output` is dropped; any
    /// other UID is returned unchanged.
    public static func physicalKey(_ uid: String) -> String {
        for suffix in [":input", ":output"] where uid.lowercased().hasSuffix(suffix) {
            return String(uid.dropLast(suffix.count))
        }
        return uid
    }

    /// What to do with the microphone. `picked` is the UID the person chose
    /// this call, or nil while it follows the system default.
    public static func micAction(picked: String?, before: AudioRouteSnapshot, after: AudioRouteSnapshot) -> MicAction {
        decide(picked: picked, before: before.defaultInput, after: after.defaultInput, present: after)
    }

    /// What to do with the speaker, by the same rules on the outputs.
    public static func speakerAction(picked: String?, before: AudioRouteSnapshot, after: AudioRouteSnapshot) -> MicAction {
        decide(picked: picked, before: before.defaultOutput, after: after.defaultOutput, present: after)
    }

    /// The snapshot to remember after a change: a default that is missing for
    /// a moment keeps the last one known.
    public static func carried(from before: AudioRouteSnapshot, to after: AudioRouteSnapshot) -> AudioRouteSnapshot {
        var carried = after
        carried.defaultInput = after.defaultInput ?? before.defaultInput
        carried.defaultOutput = after.defaultOutput ?? before.defaultOutput
        return carried
    }

    /// The physical devices listed before and not after. A headset dropping
    /// its call-profile input while its output stays is not lost.
    public static func lost(from before: AudioRouteSnapshot, to after: AudioRouteSnapshot) -> Set<String> {
        let keys = { (snapshot: AudioRouteSnapshot) in Set(snapshot.inputs.union(snapshot.outputs).map(physicalKey)) }
        return keys(before).subtracting(keys(after))
    }

    /// Whether the device the person picked vanished and returned within one
    /// burst of changes. WebRTC's audio device drops a device that vanishes
    /// back to the system default, so the pick must be bound again. Without
    /// a pick nothing is: WebRTC follows the system default by itself.
    public static func bounced(picked: String?, lost: Set<String>) -> Bool {
        guard let picked else { return false }
        return lost.contains(physicalKey(picked))
    }

    private static func decide(picked: String?, before: String?, after: String?, present: AudioRouteSnapshot) -> MicAction {
        if let picked {
            let keys = Set((present.inputs.union(present.outputs)).map(physicalKey))
            return keys.contains(physicalKey(picked)) ? .keep(.pickedStillPresent) : .fallBack(gone: picked)
        }
        guard let after else { return .keep(.noDefaultYet) }
        if let before, physicalKey(before) == physicalKey(after) { return .keep(.sameDevice) }
        return .follow(to: after)
    }
}
