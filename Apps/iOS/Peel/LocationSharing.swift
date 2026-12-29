import CoreLocation
import MapKit
import PeelCore
import PeelUI
import SwiftUI
import UIKit

/// One-shot current-location fix returned by `CurrentLocationFetcher`.
struct LocationFix: Equatable, Sendable {
    let lat: Double
    let lng: Double
    let accuracy: Double?
    let isReducedAccuracy: Bool
    let timestamp: Date

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    var payload: LocationPayload {
        LocationPayload.staticPin(
            lat: lat,
            lng: lng,
            accuracy: accuracy,
            ts: timestamp.millisecondsSince1970
        )
    }

    var formattedCoordinates: String {
        String(format: "%.4f, %.4f", locale: Locale(identifier: "en_US_POSIX"), lat, lng)
    }
}

/// Fetches a single foreground (`WhenInUse`) GPS/network location fix on iOS.
/// Never starts background updates or requests Always authorization.
@MainActor @Observable
final class CurrentLocationFetcher: NSObject, CLLocationManagerDelegate {
    enum State: Equatable {
        case idle
        case locating
        case ready(LocationFix)
        case denied
        case failed(String)
    }

    private static let purposeKey = "ShareLocation"
    private static let timeoutSeconds: UInt64 = 15

    var state: State = .idle

    @ObservationIgnored private var manager: CLLocationManager?
    @ObservationIgnored private var authContinuation: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var fixContinuation: CheckedContinuation<Result<LocationFix, Error>, Never>?
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?

    func fetch() async {
        cancelPending()
        state = .locating

        let manager = ensureManager()
        if manager.authorizationStatus == .notDetermined {
            await withCheckedContinuation { continuation in
                authContinuation = continuation
                manager.requestWhenInUseAuthorization()
            }
        }

        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            break
        case .denied, .restricted:
            state = .denied
            return
        default:
            state = .denied
            return
        }

        manager.desiredAccuracy = kCLLocationAccuracyBest

        let result: Result<LocationFix, Error> = await withCheckedContinuation { continuation in
            fixContinuation = continuation
            timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.timeoutSeconds * 1_000_000_000)
                guard !Task.isCancelled else { return }
                self?.finishFix(.failure(PeelError(String(localized: "Timed out waiting for your location. Try again."))))
            }
            manager.requestLocation()
        }

        switch result {
        case .success(let fix):
            state = .ready(fix)
        case .failure(let error):
            if let clError = error as? CLError, clError.code == .denied {
                state = .denied
            } else {
                state = .failed(error.localizedDescription)
            }
        }
    }

    func requestPreciseAccuracyAndRefetch() async {
        let manager = ensureManager()
        guard manager.accuracyAuthorization == .reducedAccuracy else {
            await fetch()
            return
        }
        await withCheckedContinuation { continuation in
            manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: Self.purposeKey) { _ in
                continuation.resume()
            }
        }
        await fetch()
    }

    func cancelPending() {
        timeoutTask?.cancel()
        timeoutTask = nil
        if let auth = authContinuation {
            authContinuation = nil
            auth.resume()
        }
        if let fix = fixContinuation {
            fixContinuation = nil
            fix.resume(returning: .failure(CancellationError()))
        }
    }

    private func ensureManager() -> CLLocationManager {
        if let manager { return manager }
        let created = CLLocationManager()
        created.delegate = self
        self.manager = created
        return created
    }

    private func finishFix(_ result: Result<LocationFix, Error>) {
        timeoutTask?.cancel()
        timeoutTask = nil
        guard let continuation = fixContinuation else { return }
        fixContinuation = nil
        continuation.resume(returning: result)
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self, status != .notDetermined else { return }
            self.authContinuation?.resume()
            self.authContinuation = nil
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let best = locations.last else { return }
        let lat = best.coordinate.latitude
        let lng = best.coordinate.longitude
        let accuracy: Double? = best.horizontalAccuracy >= 0 ? best.horizontalAccuracy : nil
        let timestamp = best.timestamp
        let reduced = manager.accuracyAuthorization == .reducedAccuracy
        Task { @MainActor [weak self] in
            guard LocationPayload.isValidCoordinate(lat: lat, lng: lng) else {
                self?.finishFix(.failure(PeelError(String(localized: "Received an invalid location."))))
                return
            }
            self?.finishFix(.success(LocationFix(
                lat: lat,
                lng: lng,
                accuracy: accuracy,
                isReducedAccuracy: reduced,
                timestamp: timestamp
            )))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.finishFix(.failure(error))
        }
    }
}

/// Map confirmation sheet for sending a one-time current location pin or starting
/// a live-location sharing session (15 min, 1 hour, or 8 hours).
struct LocationConfirmSheet: View {
    enum ShareMode: String, CaseIterable, Identifiable {
        case current
        case live

        var id: String { rawValue }

        var title: String {
            switch self {
            case .current: String(localized: "Current Location")
            case .live: String(localized: "Live Location")
            }
        }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let composer: ComposerID

    @State private var fetcher = CurrentLocationFetcher()
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var shareMode: ShareMode = .current
    @State private var duration: LiveLocationDuration = .hour1
    @State private var sending = false
    /// Why the last try did not go: the chat's notice, which this sheet covers.
    @State private var problem: String?
    @State private var pendingTribeShare: PendingTribeShare?

    /// A live share waiting for the person's yes to what it costs: at the
    /// price they are shown, whatever the tribe charges by the time they answer.
    private struct PendingTribeShare {
        let fix: LocationFix
        let priceMsat: UInt64
    }

    private var tribe: Tribe? {
        composer.chat.flatMap { model.tribes[$0] }
    }

    var body: some View {
        NavigationStack {
            Group {
                switch fetcher.state {
                case .idle, .locating:
                    VStack(spacing: Theme.Space.md) {
                        PeelSpinner(size: 28, tint: Theme.accent)
                        Text("Finding your location…")
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.secondaryText)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                case .denied:
                    VStack(spacing: Theme.Space.md) {
                        Image(systemName: "location.slash")
                            .font(.system(size: 36))
                            .foregroundStyle(Theme.secondaryText)
                        Text("Location access is off")
                            .phoneFont(.headline)
                        Text("Allow Peel to access your location while using the app in Settings to share where you are.")
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.secondaryText)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, Theme.Space.xl)
                        HStack(spacing: Theme.Space.md) {
                            Button("Open Settings") {
                                PageLocationAuthorizer.openSettings()
                            }
                            .buttonStyle(.borderedProminent)
                            Button("Try Again") {
                                Task { await fetcher.fetch() }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                case .failed(let message):
                    VStack(spacing: Theme.Space.md) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 34))
                            .foregroundStyle(Theme.secondaryText)
                        Text("Couldn't get your location")
                            .phoneFont(.headline)
                        Text(message)
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.secondaryText)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, Theme.Space.xl)
                        Button("Try Again") {
                            Task { await fetcher.fetch() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                case .ready(let fix):
                    VStack(spacing: 0) {
                        Map(position: $cameraPosition) {
                            Marker("Your location", coordinate: fix.coordinate)
                        }
                        .mapControls {
                            MapCompass()
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        VStack(spacing: Theme.Space.md) {
                            HStack(spacing: Theme.Space.sm) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(fix.isReducedAccuracy ? "Approximate location" : "Current location")
                                        .phoneFont(PhoneFont.message.weight(.semibold))
                                    Text(subtitle(for: fix))
                                        .phoneFont(.secondary)
                                        .foregroundStyle(Theme.secondaryText)
                                        .monospacedDigit()
                                }
                                Spacer()
                                if fix.isReducedAccuracy {
                                    Button("Use Precise") {
                                        Task { await fetcher.requestPreciseAccuracyAndRefetch() }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                Button {
                                    Task { await fetcher.fetch() }
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .accessibilityLabel("Refresh location")
                            }

                            Picker("Share mode", selection: $shareMode) {
                                ForEach(ShareMode.allCases) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)

                            if shareMode == .live {
                                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                                    Picker("Duration", selection: $duration) {
                                        ForEach(LiveLocationDuration.allCases) { preset in
                                            Text(preset.label).tag(preset)
                                        }
                                    }
                                    .pickerStyle(.segmented)

                                    if let tribe, tribe.messageAmountMsat > 0 {
                                        tribeCostNotice(for: tribe)
                                    } else {
                                        Text("Updates your location in the background until the timer ends or you tap Stop.")
                                            .phoneFont(.time)
                                            .foregroundStyle(Theme.secondaryText)
                                    }
                                }
                            }

                            Button {
                                send(fix)
                            } label: {
                                HStack(spacing: Theme.Space.sm) {
                                    if sending {
                                        PeelSpinner(size: 16, tint: .white)
                                    } else {
                                        Image(systemName: shareMode == .live ? "location.fill" : "paperplane.fill")
                                    }
                                    Text(shareMode == .live ? "Share Live Location" : "Send Current Location")
                                        .fontWeight(.semibold)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(sending || model.myAlias?.nilIfEmpty == nil)

                            if let problem { ProblemText(problem) }
                        }
                        .padding(Theme.Space.md)
                        .background(Theme.panel)
                    }
                }
            }
            .navigationTitle("Share Location")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Not once it is going: closed now, a live share would start all the same.
                    Button("Cancel") { dismiss() }
                        .disabled(sending)
                }
            }
        }
        .interactiveDismissDisabled(sending)
        .task {
            await fetcher.fetch()
        }
        .onChange(of: fetcher.state) { _, newState in
            if case .ready(let fix) = newState {
                let span = fix.isReducedAccuracy ? 0.03 : 0.008
                cameraPosition = .region(MKCoordinateRegion(
                    center: fix.coordinate,
                    span: MKCoordinateSpan(latitudeDelta: span, longitudeDelta: span)
                ))
            }
        }
        .onDisappear {
            fetcher.cancelPending()
        }
        .alert(
            "Share live location in this tribe?",
            isPresented: Binding(
                get: { pendingTribeShare != nil },
                set: { if !$0 { pendingTribeShare = nil } }
            ),
            presenting: pendingTribeShare
        ) { share in
            Button("Cancel", role: .cancel) {
                pendingTribeShare = nil
            }
            Button("Share Live Location") {
                pendingTribeShare = nil
                startLive(share.fix, tribePriceMsat: share.priceMsat)
            }
        } message: { share in
            let cost = TribeLiveLocationCost(
                durationMinutes: duration.rawValue,
                messageAmountMsat: share.priceMsat
            )
            Text("Messages in this tribe cost \(cost.pricePerMessageSats) sats each. Peel sends an update every 60 seconds while you move (at least 25 meters) and every 3 minutes while you stay still. It also sends one message when sharing starts and one when it stops.\n\nFor \(duration.label), this will cost about \(cost.minSats) to \(cost.maxSats) sats (\(cost.minMessages) to \(cost.maxMessages) messages). You can stop sharing at any time.")
        }
    }

    private func subtitle(for fix: LocationFix) -> String {
        if let accuracy = fix.accuracy, accuracy > 0 {
            return "\(fix.formattedCoordinates) · ±\(Int(accuracy.rounded())) m"
        }
        return fix.formattedCoordinates
    }

    @ViewBuilder
    private func tribeCostNotice(for tribe: Tribe) -> some View {
        let cost = TribeLiveLocationCost(
            durationMinutes: duration.rawValue,
            messageAmountMsat: tribe.messageAmountMsat
        )
        HStack(alignment: .top, spacing: Theme.Space.sm) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.accent)
                .padding(.top, 2)
            Text("Tribe updates send every 1–3 min (\(cost.pricePerMessageSats) sats each, est. \(cost.minSats)–\(cost.maxSats) sats for \(duration.label)).")
                .phoneFont(.time)
                .foregroundStyle(Theme.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }

    private func send(_ fix: LocationFix) {
        guard !sending else { return }
        switch shareMode {
        case .current:
            sending = true
            Task { ended(await model.sendLocation(fix.payload, from: composer)) }
        case .live:
            if let tribe, tribe.messageAmountMsat > 0 {
                pendingTribeShare = PendingTribeShare(fix: fix, priceMsat: tribe.messageAmountMsat)
            } else {
                // A free tribe (or one this account owns) asks nothing, but its share still
                // holds to that price, 0: once the tribe charges, the share ends.
                startLive(fix, tribePriceMsat: tribe.map(\.messageAmountMsat))
            }
        }
    }

    private func startLive(_ fix: LocationFix, tribePriceMsat: UInt64?) {
        guard !sending else { return }
        sending = true
        Task {
            ended(await LiveLocationManager.shared.start(
                fix: fix,
                duration: duration,
                composer: composer,
                tribePriceMsat: tribePriceMsat
            ))
        }
    }

    private func ended(_ went: Bool) {
        sending = false
        problem = went ? nil : composer.chat.flatMap { model.conversationNotices[$0] }
        if went { dismiss() }
    }
}

/// Top banner shown in a chat while this device is actively sharing live location in it.
struct LiveLocationActiveBanner: View {
    let session: LiveLocationManager.ActiveSession
    let onStop: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = session.remainingSeconds(at: context.date)
            HStack(spacing: Theme.Space.sm) {
                Circle()
                    .fill(.green)
                    .frame(width: 8, height: 8)
                Image(systemName: "location.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Sharing live location")
                        .phoneFont(PhoneFont.secondary.weight(.semibold))
                        .foregroundStyle(Theme.text)
                    Text(countdownText(remainingSeconds: remaining))
                        .phoneFont(.time)
                        .monospacedDigit()
                        .foregroundStyle(Theme.secondaryText)
                }
                Spacer(minLength: 8)
                Button("Stop", role: .destructive, action: onStop)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(.red)
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, 8)
            .background(Theme.panel)
            .overlay(alignment: .bottom) {
                Rectangle().fill(Theme.divider).frame(height: 1)
            }
        }
    }

    private func countdownText(remainingSeconds: TimeInterval) -> String {
        let total = max(0, Int(ceil(remainingSeconds)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d left", hours, minutes, seconds)
        }
        return String(format: "%d:%02d left", minutes, seconds)
    }
}
