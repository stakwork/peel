import CoreLocation
import Foundation
import Observation
import PeelCore
import PeelUI
import UIKit

/// Preset durations offered when starting a live-location sharing session.
enum LiveLocationDuration: Int, CaseIterable, Identifiable, Sendable {
    case minutes15 = 15
    case hour1 = 60
    case hours8 = 480

    var id: Int { rawValue }

    var seconds: TimeInterval { TimeInterval(rawValue * 60) }

    var label: String {
        switch self {
        case .minutes15: String(localized: "15 min")
        case .hour1: String(localized: "1 hour")
        case .hours8: String(localized: "8 hours")
        }
    }
}

/// Manages active foreground and background live-location sharing sessions on iOS.
///
/// Uses `CLLocationManager` started from the foreground with `WhenInUse` permission
/// (`allowsBackgroundLocationUpdates = true`, `showsBackgroundLocationIndicator = true`,
/// `pausesLocationUpdatesAutomatically = false` — never requests "Always" permission).
/// Wraps background reconnect + send calls in `UIApplication.beginBackgroundTask` so
/// updates continue publishing across network transitions while backgrounded or PIN-locked.
@MainActor @Observable
final class LiveLocationManager: NSObject, CLLocationManagerDelegate {
    static let shared = LiveLocationManager()

    struct ActiveSession: Identifiable, Equatable, Sendable {
        let id: String
        let chat: String
        let thread: String?
        let isTribe: Bool
        /// The most a message of this share may pay (msat): the tribe's price
        /// as the person agreed to it; nothing in a direct message.
        let priceAtMost: UInt64
        let startedAt: Date
        let expiresAt: Date
        var seq: Int
        var lastSentLat: Double
        var lastSentLng: Double
        var lastSentAt: Date

        func remainingSeconds(at now: Date = .now) -> TimeInterval {
            max(0, expiresAt.timeIntervalSince(now))
        }
    }

    /// Active live-location sessions, keyed by conversation pubkey (`chat`).
    private(set) var sessions: [String: ActiveSession] = [:]

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var locationManager: CLLocationManager?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var inFlightChats: Set<String> = []

    private override init() {
        super.init()
    }

    func use(_ model: AppModel) {
        self.model = model
    }

    func session(in chat: String) -> ActiveSession? {
        sessions[chat]
    }

    /// Starts a live-location sharing session from the foreground after obtaining an initial fix.
    /// Sends the initial `kind: "live"` (`seq: 0`) message via `composer`, then begins
    /// continuous background location updates until `expires_at` or manual `stop(chat:)`.
    /// `tribePriceMsat` is a tribe's price per message as the person was shown it, which no
    /// message of the share may exceed; nil in a direct message.
    @discardableResult
    func start(
        fix: LocationFix,
        duration: LiveLocationDuration,
        composer: ComposerID,
        tribePriceMsat: UInt64?
    ) async -> Bool {
        guard let model, let chat = composer.chat else { return false }

        let manager = ensureManager()
        guard manager.authorizationStatus == .authorizedWhenInUse
                || manager.authorizationStatus == .authorizedAlways else {
            return false
        }

        let now = Date.now
        let expiresAt = now.addingTimeInterval(duration.seconds)
        let sessionID = UUID().uuidString.lowercased()
        let startPayload = LocationPayload.liveStart(
            id: sessionID,
            lat: fix.lat,
            lng: fix.lng,
            accuracy: fix.accuracy,
            ts: now.millisecondsSince1970,
            expiresAt: expiresAt.millisecondsSince1970,
            seq: 0
        )

        let priceAtMost = tribePriceMsat ?? 0
        let sent = await model.sendLocation(startPayload, from: composer, priceAtMost: priceAtMost)
        guard sent else { return false }

        // The share this one takes the place of ends only now: a start that was refused ends nothing,
        // and what the old one said of its price is not said of this one.
        stop(chat: chat)
        model.conversationNotices[chat] = nil
        sessions[chat] = ActiveSession(
            id: sessionID,
            chat: chat,
            thread: composer.thread,
            isTribe: tribePriceMsat != nil,
            priceAtMost: priceAtMost,
            startedAt: now,
            expiresAt: expiresAt,
            seq: 0,
            lastSentLat: fix.lat,
            lastSentLng: fix.lng,
            lastSentAt: now
        )
        startUpdatingIfNeeded()
        scheduleExpiryTimer()
        return true
    }

    /// Stops live-location sharing in `chat`, sends `live_stop`, and stops GPS updates
    /// if no other sessions remain active.
    func stop(chat: String) {
        guard let session = end(chat: chat) else { return }
        let stopPayload = LocationPayload.liveStop(
            id: session.id,
            ts: Date.now.millisecondsSince1970,
            seq: session.seq + 1
        )
        publishInBackgroundTask(name: "Peel.LiveLocation.Stop") { [weak self] in
            await self?.send(stopPayload, of: session) { true }
        }
    }

    /// Ends the session in `chat` on this device, telling nobody, and stops GPS updates
    /// if no other sessions remain active.
    @discardableResult
    private func end(chat: String) -> ActiveSession? {
        guard let session = sessions.removeValue(forKey: chat) else { return nil }
        inFlightChats.remove(chat)
        stopUpdatingIfIdle()
        scheduleExpiryTimer()
        return session
    }

    /// Stops all active sessions (e.g. when signing out or forgetting the account).
    func stopAll() {
        let activeChats = Array(sessions.keys)
        for chat in activeChats {
            stop(chat: chat)
        }
    }

    // MARK: - CLLocationManager lifecycle

    private func ensureManager() -> CLLocationManager {
        if let locationManager { return locationManager }
        let created = CLLocationManager()
        created.delegate = self
        self.locationManager = created
        return created
    }

    private func startUpdatingIfNeeded() {
        guard !sessions.isEmpty else { return }
        let manager = ensureManager()
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.pausesLocationUpdatesAutomatically = false
        manager.startUpdatingLocation()
    }

    private func stopUpdatingIfIdle() {
        guard sessions.isEmpty, let manager = locationManager else { return }
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        manager.showsBackgroundLocationIndicator = false
    }

    private func scheduleExpiryTimer() {
        expiryTask?.cancel()
        expiryTask = nil
        guard let earliest = sessions.values.map(\.expiresAt).min() else { return }
        let delay = max(0, earliest.timeIntervalSinceNow)
        expiryTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            self?.expireDueSessions()
        }
    }

    private func expireDueSessions() {
        let now = Date.now
        let expiredChats = sessions.values.filter { now >= $0.expiresAt }.map(\.chat)
        for chat in expiredChats {
            stop(chat: chat)
        }
        scheduleExpiryTimer()
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        let lat = latest.coordinate.latitude
        let lng = latest.coordinate.longitude
        let accuracy: Double? = latest.horizontalAccuracy >= 0 ? latest.horizontalAccuracy : nil
        let fixTime = latest.timestamp
        Task { @MainActor [weak self] in
            self?.handleLocationUpdate(lat: lat, lng: lng, accuracy: accuracy, timestamp: fixTime)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            if status == .denied || status == .restricted {
                self?.stopAll()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Transient CoreLocation errors are ignored; continuous updates keep running until stopped or expired.
    }

    // MARK: - Throttled publishing

    private func handleLocationUpdate(lat: Double, lng: Double, accuracy: Double?, timestamp: Date) {
        guard LocationPayload.isValidCoordinate(lat: lat, lng: lng) else { return }
        let now = Date.now

        // Expire any sessions whose timer has elapsed before sending updates.
        let expiredChats = sessions.values.filter { now >= $0.expiresAt }.map(\.chat)
        for chat in expiredChats {
            stop(chat: chat)
        }
        // A tribe left or closed to this account, or a contact removed, ends its share:
        // back in the chat, sharing there again needs a new yes.
        for chat in Array(sessions.keys) where model?.takesMessages(in: chat) == false {
            end(chat: chat)
        }
        guard !sessions.isEmpty else { return }

        let currentLocation = CLLocation(latitude: lat, longitude: lng)
        for chat in Array(sessions.keys) {
            guard var session = sessions[chat], !inFlightChats.contains(chat) else { continue }
            let elapsed = now.timeIntervalSince(session.lastSentAt)
            let previousLocation = CLLocation(latitude: session.lastSentLat, longitude: session.lastSentLng)
            let distance = currentLocation.distance(from: previousLocation)
            let throttle = LiveLocationThrottle.forChat(isTribe: session.isTribe)
            guard throttle.shouldSend(elapsedSeconds: elapsed, distanceMeters: distance) else { continue }

            let nextSeq = session.seq + 1
            let updatePayload = LocationPayload.liveUpdate(
                id: session.id,
                lat: lat,
                lng: lng,
                accuracy: accuracy,
                ts: now.millisecondsSince1970,
                seq: nextSeq
            )

            // Reserve sequence number and update throttle watermark immediately to prevent
            // concurrent duplicate sends while the background task reconnects/publishes.
            session.seq = nextSeq
            session.lastSentLat = lat
            session.lastSentLng = lng
            session.lastSentAt = now
            sessions[chat] = session
            inFlightChats.insert(chat)

            publishInBackgroundTask(name: "Peel.LiveLocation.Update") { [weak self, session] in
                defer { self?.inFlightChats.remove(chat) }
                await self?.send(updatePayload, of: session) { self?.sessions[chat]?.id == session.id }
            }
        }
    }

    /// Sends one of `session`'s events, if it is still wanted once connected.
    /// One refused for the tribe's price ends the share and says so, unless its
    /// time ran out or another share took its place. After any other failure
    /// the next update may go.
    private func send(_ event: LocationPayload, of session: ActiveSession, if isWanted: () -> Bool) async {
        guard let model else { return }
        do {
            try await model.sendLiveLocationEvent(
                event, to: session.chat, inThread: session.thread, priceAtMost: session.priceAtMost, if: isWanted
            )
        } catch Engine.Failure.tribePriceRose {
            let current = sessions[session.chat]
            guard current == nil || current?.id == session.id, Date.now < session.expiresAt else { return }
            end(chat: session.chat)
            model.liveLocationCostsMore(in: session.chat)
        } catch {}
    }

    private func publishInBackgroundTask(name: String, _ work: @escaping @MainActor () async -> Void) {
        final class TaskBox: @unchecked Sendable {
            var id: UIBackgroundTaskIdentifier = .invalid
        }
        let box = TaskBox()
        box.id = UIApplication.shared.beginBackgroundTask(withName: name) {
            // UIKit calls the expiration handler on the main thread.
            MainActor.assumeIsolated {
                let id = box.id
                if id != .invalid {
                    box.id = .invalid
                    UIApplication.shared.endBackgroundTask(id)
                }
            }
        }
        Task { @MainActor in
            defer {
                let id = box.id
                if id != .invalid {
                    box.id = .invalid
                    UIApplication.shared.endBackgroundTask(id)
                }
            }
            await work()
        }
    }
}
