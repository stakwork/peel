import MapKit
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

/// Inline MapKit map card shown in a chat bubble for a shared location.
/// Tapping opens `LocationMapViewer`.
struct LocationCardView: View {
    let location: LocationPayload
    let onTap: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var snapshot: CGImage?
    @State private var loaded = false

    private static let cardWidth: CGFloat = 260
    private static let mapHeight: CGFloat = 148

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 0) {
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

                    // Pin centered on the shared coordinate.
                    Image(systemName: "mappin.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.red, .white)
                        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                }
                .frame(width: Self.cardWidth, height: Self.mapHeight)
                .clipped()

                HStack(spacing: Theme.Space.sm) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(location.displayLabel ?? String(localized: "Shared location", table: "Shared"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        if let coords = location.formattedCoordinates {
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
            .clipShape(shape)
            .overlay(shape.strokeBorder(Theme.divider, lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(location.displayLabel ?? String(localized: "Shared location", table: "Shared"))
        .accessibilityHint("Opens full-screen map")
        .task(id: "\(location.id)-\(isDark)") {
            guard let (lat, lng) = location.coordinates else {
                loaded = true
                return
            }
            let size = CGSize(width: Self.cardWidth, height: Self.mapHeight)
            if let hit = LocationSnapshotCache.shared.cached(lat: lat, lng: lng, size: size, dark: isDark) {
                snapshot = hit
                loaded = true
                return
            }
            snapshot = await LocationSnapshotCache.shared.snapshot(lat: lat, lng: lng, size: size, dark: isDark)
            loaded = true
        }
    }
}

/// Full-screen interactive MapKit viewer for a shared location, with a button to
/// open the pin directly in Apple Maps.
struct LocationMapViewer: View {
    let state: LocationViewerState
    let onClose: () -> Void

    private var coordinate: CLLocationCoordinate2D {
        if let (lat, lng) = state.location.coordinates {
            return CLLocationCoordinate2D(latitude: lat, longitude: lng)
        }
        return CLLocationCoordinate2D(latitude: 0, longitude: 0)
    }

    private var pinTitle: String {
        state.location.displayLabel ?? state.sender
    }

    var body: some View {
        let initialRegion = MKCoordinateRegion(
            center: coordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)
        )
        ZStack(alignment: .top) {
            Map(initialPosition: .region(initialRegion)) {
                Marker(pinTitle, coordinate: coordinate)
            }
            .mapControls {
                MapCompass()
                MapScaleView()
            }
            .ignoresSafeArea()

            header
        }
        #if os(macOS)
        .onExitCommand(perform: onClose)
        #endif
    }

    private var header: some View {
        HStack(spacing: Theme.Space.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(state.location.displayLabel ?? state.sender)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if state.location.displayLabel != nil {
                        Text(state.sender)
                        Text("·")
                    }
                    Text(state.date.formatted(date: .abbreviated, time: .shortened))
                    if let coords = state.location.formattedCoordinates {
                        Text("·")
                        Text(coords).monospacedDigit()
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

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
}
