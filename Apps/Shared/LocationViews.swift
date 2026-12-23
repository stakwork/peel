import CoreLocation
import MapKit
import Observation
import PeelCore
import PeelUI
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// In-memory cache of MapKit snapshots for inline chat location cards.
@MainActor
final class LocationSnapshotCache {
    static let shared = LocationSnapshotCache()

    private final class ImageBox {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private let cache: NSCache<NSString, ImageBox> = {
        let c = NSCache<NSString, ImageBox>()
        c.countLimit = 80
        return c
    }()

    private func cacheKey(lat: Double, lng: Double, width: Int, height: Int, dark: Bool) -> NSString {
        let latKey = String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), lat)
        let lngKey = String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), lng)
        return "\(latKey),\(lngKey)|\(width)x\(height)|\(dark ? "d" : "l")" as NSString
    }

    func cached(lat: Double, lng: Double, size: CGSize, dark: Bool) -> CGImage? {
        cache.object(forKey: cacheKey(lat: lat, lng: lng, width: Int(size.width), height: Int(size.height), dark: dark))?.image
    }

    func snapshot(lat: Double, lng: Double, size: CGSize, dark: Bool) async -> CGImage? {
        let key = cacheKey(lat: lat, lng: lng, width: Int(size.width), height: Int(size.height), dark: dark)
        if let hit = cache.object(forKey: key) { return hit.image }

        let options = MKMapSnapshotter.Options()
        options.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: lat, longitude: lng),
            span: MKCoordinateSpan(latitudeDelta: 0.008, longitudeDelta: 0.008)
        )
        options.size = size
        options.showsBuildings = true
        #if os(iOS)
        options.traitCollection = UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceStyle: dark ? .dark : .light),
            UITraitCollection(displayScale: 2),
        ])
        #else
        options.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        #endif

        let snapshotter = MKMapSnapshotter(options: options)
        guard let result = try? await snapshotter.start() else { return nil }
        #if os(iOS)
        guard let cgImage = result.image.cgImage else { return nil }
        #else
        guard let cgImage = result.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        #endif
        cache.setObject(ImageBox(cgImage), forKey: key)
        return cgImage
    }
}

/// Inline MapKit map card shown in a chat bubble for a shared or live location.
/// Tapping opens `LocationMapViewer`.
struct LocationCardView: View {
    let location: LocationPayload
    let liveState: LiveLocationState?
    let onStop: (() -> Void)?
    let onTap: () -> Void

    init(
        location: LocationPayload,
        liveState: LiveLocationState? = nil,
        onStop: (() -> Void)? = nil,
        onTap: @escaping () -> Void
    ) {
        self.location = location
        self.liveState = liveState
        self.onStop = onStop
        self.onTap = onTap
    }

    @Environment(\.colorScheme) private var colorScheme
    @State private var snapshot: CGImage?
    @State private var loaded = false

    private static let cardWidth: CGFloat = 260
    private static let mapHeight: CGFloat = 148

    private var isDark: Bool { colorScheme == .dark }
    private var isLive: Bool { location.kind == .live || liveState != nil }

    private var effectiveCoordinates: (lat: Double, lng: Double)? {
        liveState?.coordinates ?? location.coordinates
    }

    private var effectiveFormattedCoordinates: String? {
        liveState?.formattedCoordinates ?? location.formattedCoordinates
    }

    private var snapshotTaskID: String {
        let coordKey = effectiveFormattedCoordinates ?? "none"
        return "\(location.id)-\(liveState?.latestSeq ?? 0)-\(coordKey)-\(isDark)"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onTap) {
                VStack(alignment: .leading, spacing: 0) {
                    ZStack(alignment: .topLeading) {
                        ZStack {
                            if let snapshot {
                                Image(decorative: snapshot, scale: 2)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: Self.cardWidth, height: Self.mapHeight)
                                    .clipped()
                            } else {
                                Rectangle()
                                    .fill(Theme.panel)
                                    .frame(width: Self.cardWidth, height: Self.mapHeight)
                                if !loaded {
                                    PeelSpinner(size: 20, tint: Theme.secondaryText)
                                }
                            }

                            // Pin centered on the latest coordinate.
                            Image(systemName: isLive ? "location.circle.fill" : "mappin.circle.fill")
                                .font(.system(size: 28))
                                .foregroundStyle(isLive ? .blue : .red, .white)
                                .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                        }
                        .frame(width: Self.cardWidth, height: Self.mapHeight)
                        .clipped()

                        if isLive {
                            TimelineView(.periodic(from: .now, by: 15)) { context in
                                liveBadge(at: context.date)
                            }
                            .padding(8)
                        }
                    }

                    footer
                }
            }
            .buttonStyle(.plain)

            if isLive, let onStop {
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    if liveState?.isActive(at: context.date) ?? true {
                        HStack {
                            Spacer()
                            Button("Stop Sharing", role: .destructive, action: onStop)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.red)
                                .buttonStyle(.plain)
                            Spacer()
                        }
                        .padding(.vertical, 8)
                        .frame(width: Self.cardWidth)
                        .background(Theme.panel)
                        .overlay(alignment: .top) {
                            Rectangle().fill(Theme.divider).frame(height: 1)
                        }
                    }
                }
            }
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(Theme.divider, lineWidth: 1))
        .contentShape(shape)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityHint("Opens full-screen map")
        .task(id: snapshotTaskID) {
            guard let (lat, lng) = effectiveCoordinates else {
                loaded = true
                return
            }
            let size = CGSize(width: Self.cardWidth, height: Self.mapHeight)
            if let hit = LocationSnapshotCache.shared.cached(lat: lat, lng: lng, size: size, dark: isDark) {
                snapshot = hit
                loaded = true
                return
            }
            if let rendered = await LocationSnapshotCache.shared.snapshot(lat: lat, lng: lng, size: size, dark: isDark) {
                snapshot = rendered
            }
            loaded = true
        }
    }

    private var accessibilityTitle: String {
        if isLive {
            return liveState?.statusText() ?? String(localized: "Live location", table: "Shared")
        }
        return location.displayLabel ?? String(localized: "Shared location", table: "Shared")
    }

    @ViewBuilder
    private func liveBadge(at date: Date) -> some View {
        let active = liveState?.isActive(at: date) ?? false
        let text = liveState?.statusText(at: date) ?? String(localized: "Live location", table: "Shared")
        HStack(spacing: 5) {
            Circle()
                .fill(active ? Color.green : Theme.secondaryText)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Theme.text)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.divider.opacity(0.6), lineWidth: 0.75))
    }

    private var footer: some View {
        HStack(spacing: Theme.Space.sm) {
            VStack(alignment: .leading, spacing: 2) {
                if isLive {
                    TimelineView(.periodic(from: .now, by: 15)) { context in
                        let active = liveState?.isActive(at: context.date) ?? false
                        Text(active
                             ? String(localized: "Live location", table: "Shared")
                             : String(localized: "Live location ended", table: "Shared"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                    }
                } else {
                    Text(location.displayLabel ?? String(localized: "Shared location", table: "Shared"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                }
                if let coords = effectiveFormattedCoordinates {
                    Text(coords)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Image(systemName: "map")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.secondaryText)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(width: Self.cardWidth, alignment: .leading)
        .background(Theme.panel)
    }
}

/// Lightweight `WhenInUse` location authorizer for `LocationMapViewer` on iOS and macOS,
/// enabling the user's own blue-dot location on the map when permitted and staying quiet if denied.
@MainActor @Observable
private final class ViewerLocationAuthorizer: NSObject, CLLocationManagerDelegate {
    private(set) var isAuthorized = false
    @ObservationIgnored private var manager: CLLocationManager?

    func requestIfNeeded() {
        let manager: CLLocationManager
        if let existing = self.manager {
            manager = existing
        } else {
            let created = CLLocationManager()
            created.delegate = self
            self.manager = created
            manager = created
        }
        let status = manager.authorizationStatus
        isAuthorized = Self.isLocationAuthorized(status)
        if status == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            self?.isAuthorized = Self.isLocationAuthorized(status)
        }
    }

    private nonisolated static func isLocationAuthorized(_ status: CLAuthorizationStatus) -> Bool {
        #if os(iOS)
        status == .authorizedWhenInUse || status == .authorizedAlways
        #else
        status == .authorizedAlways
        #endif
    }
}

/// Full-screen interactive MapKit viewer for a shared or live location, showing the
/// user's own location when permitted and offering an external maps button (Apple Maps
/// or Google Maps on iOS; Apple Maps on macOS). For live locations, updates the pin
/// and status badge in real time as `live_update` / `live_stop` messages arrive.
struct LocationMapViewer: View {
    @Environment(AppModel.self) private var model
    let state: LocationViewerState
    let onClose: () -> Void

    @State private var cameraPosition: MapCameraPosition
    @State private var locationAuthorizer = ViewerLocationAuthorizer()
    #if os(iOS)
    @State private var showMapAppPicker = false
    #endif

    init(state: LocationViewerState, onClose: @escaping () -> Void) {
        self.state = state
        self.onClose = onClose
        let coord: CLLocationCoordinate2D
        if let live = state.liveLocation {
            coord = CLLocationCoordinate2D(latitude: live.lat, longitude: live.lng)
        } else if let (lat, lng) = state.location.coordinates {
            coord = CLLocationCoordinate2D(latitude: lat, longitude: lng)
        } else {
            coord = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        }
        _cameraPosition = State(initialValue: .region(MKCoordinateRegion(
            center: coord,
            span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)
        )))
    }

    private var currentLiveState: LiveLocationState? {
        guard state.location.kind == .live else { return nil }
        return model.liveLocationState(id: state.location.id) ?? state.liveLocation
    }

    private var coordinate: CLLocationCoordinate2D {
        if let live = currentLiveState {
            return CLLocationCoordinate2D(latitude: live.lat, longitude: live.lng)
        }
        if let (lat, lng) = state.location.coordinates {
            return CLLocationCoordinate2D(latitude: lat, longitude: lng)
        }
        return CLLocationCoordinate2D(latitude: 0, longitude: 0)
    }

    private var formattedCoordinates: String? {
        currentLiveState?.formattedCoordinates ?? state.location.formattedCoordinates
    }

    private var displayDate: Date {
        currentLiveState?.updatedDate ?? state.date
    }

    private var pinTitle: String {
        state.location.displayLabel ?? state.sender
    }

    var body: some View {
        ZStack(alignment: .top) {
            Map(position: $cameraPosition) {
                Marker(pinTitle, coordinate: coordinate)
                if locationAuthorizer.isAuthorized {
                    UserAnnotation()
                }
            }
            .mapControls {
                if locationAuthorizer.isAuthorized {
                    MapUserLocationButton()
                }
                MapCompass()
                MapScaleView()
            }
            .ignoresSafeArea()

            header
        }
        .onAppear {
            locationAuthorizer.requestIfNeeded()
        }
        .onChange(of: currentLiveState?.latestSeq) { _, _ in
            guard let live = currentLiveState else { return }
            let updated = CLLocationCoordinate2D(latitude: live.lat, longitude: live.lng)
            withAnimation(.easeInOut(duration: 0.35)) {
                cameraPosition = .region(MKCoordinateRegion(
                    center: updated,
                    span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)
                ))
            }
        }
        #if os(iOS)
        .confirmationDialog("Open in Maps", isPresented: $showMapAppPicker, titleVisibility: .visible) {
            Button("Apple Maps") { openInAppleMaps() }
            Button("Google Maps") { openInGoogleMaps() }
            Button("Cancel", role: .cancel) {}
        }
        #else
        .onExitCommand(perform: onClose)
        #endif
    }

    private var header: some View {
        HStack(spacing: Theme.Space.md) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(state.location.displayLabel ?? state.sender)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                    if let live = currentLiveState {
                        TimelineView(.periodic(from: .now, by: 15)) { context in
                            let active = live.isActive(at: context.date)
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(active ? Color.green : Theme.secondaryText)
                                    .frame(width: 6, height: 6)
                                Text(live.statusText(at: context.date))
                                    .font(.system(size: 11, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(active ? Theme.text : Theme.secondaryText)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.panel.opacity(0.85), in: Capsule())
                        }
                    }
                }
                HStack(spacing: 6) {
                    if state.location.displayLabel != nil {
                        Text(state.sender)
                        Text("·")
                    }
                    Text(displayDate.formatted(date: .abbreviated, time: .shortened))
                    if let coords = formattedCoordinates {
                        Text("·")
                        Text(coords).monospacedDigit()
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            #if os(iOS)
            Button {
                showMapAppPicker = true
            } label: {
                Image(systemName: "map")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Theme.text)
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Open in Maps")
            .accessibilityLabel("Open in Maps")
            #else
            Button(action: openInAppleMaps) {
                Image(systemName: "map")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Theme.text)
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Open in Apple Maps")
            .accessibilityLabel("Open in Apple Maps")
            #endif

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Close")
            .accessibilityLabel("Close")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(Theme.divider.opacity(0.6), lineWidth: 1)
        )
        .padding(.horizontal, Theme.Space.md)
        .padding(.top, Theme.Space.md)
    }

    private func openInAppleMaps() {
        let placemark = MKPlacemark(coordinate: coordinate)
        let item = MKMapItem(placemark: placemark)
        item.name = pinTitle
        item.openInMaps()
    }

    #if os(iOS)
    private func openInGoogleMaps() {
        let coords = String(
            format: "%.6f,%.6f",
            locale: Locale(identifier: "en_US_POSIX"),
            coordinate.latitude,
            coordinate.longitude
        )
        if let appURL = URL(string: "comgooglemaps://?q=\(coords)&center=\(coords)&zoom=15"),
           UIApplication.shared.canOpenURL(appURL) {
            UIApplication.shared.open(appURL)
        } else if let webURL = URL(string: "https://www.google.com/maps/search/?api=1&query=\(coords)") {
            UIApplication.shared.open(webURL)
        }
    }
    #endif
}
