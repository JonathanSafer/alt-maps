import CoreLocation
import MapKit
import SwiftUI

struct ContentView: View {
    @StateObject private var model = LocationModel()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("flipDishDirection") private var flipDishDirection = false
    @State private var camera: MapCameraPosition = .automatic
    @State private var following = true
    @State private var followSpan = MKCoordinateSpan(latitudeDelta: 0.0081, longitudeDelta: 0.0081)
    @State private var hasCentered = false
    @State private var followArmed = false
    @State private var mapHeading = 0.0
    @State private var mapPitch = 0.0
    @State private var cameraDistance = 1200.0

    var body: some View {
        ZStack(alignment: .top) {
            Map(position: $camera) {
                if let displayed = model.displayed {
                    Annotation("Dish", coordinate: displayed.coordinate, anchor: .center) {
                        DishMarker(headingDeg: arrowHeading)
                    }
                    if let accuracy = displayed.accuracyM, accuracy > 0 {
                        MapCircle(center: displayed.coordinate, radius: accuracy)
                            .foregroundStyle(Color.accentColor.opacity(0.12))
                            .stroke(Color.accentColor.opacity(0.7), lineWidth: 1)
                    }
                }
            }
            .mapStyle(.standard(elevation: .realistic))
            .mapControls {
                MapCompass()
                MapScaleView()
            }
            .onMapCameraChange(frequency: .continuous) { context in
                followSpan = context.region.span
                mapHeading = context.camera.heading
                mapPitch = context.camera.pitch
                cameraDistance = context.camera.distance
                guard following, hasCentered, let displayed = model.displayed else { return }
                let threshold = max(20, context.region.span.latitudeDelta * 111_000 * 0.05)
                let distance = metersBetween(context.region.center, displayed.coordinate)
                if distance <= threshold {
                    followArmed = true
                } else if followArmed {
                    following = false
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 10)
                    .onChanged { _ in
                        following = false
                    }
            )
            .ignoresSafeArea()

            VStack(spacing: 12) {
                if let error = model.error {
                    ErrorBanner(error: error) {
                        Task { await model.refresh() }
                    }
                } else if model.fix == nil || DishClient.usesMockDish {
                    StatusBanner(text: model.statusText, mock: DishClient.usesMockDish)
                }

                Spacer()

                HStack {
                    Spacer()
                    Button(action: recenter) {
                        Image(systemName: following ? "location.fill" : "location")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(following ? Color.accentColor : Color.primary)
                            .frame(width: 48, height: 48)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .accessibilityLabel("Recenter on dish")
                }
                .padding(.horizontal, 16)

                FixCard(
                    fix: model.fix,
                    isUpdating: model.isUpdating,
                    gpsInhibited: model.gpsInhibited,
                    flipDishDirection: $flipDishDirection
                )
            }
            .padding(.top, 12)
            .padding(.bottom, 10)
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                model.start()
            } else {
                model.stop()
            }
        }
        .onChange(of: model.displayed) { _, displayed in
            guard following, let displayed else { return }
            follow(displayed)
        }
    }

    private func follow(_ fix: DishFix) {
        if !hasCentered {
            followSpan = MKCoordinateSpan(latitudeDelta: 0.0081, longitudeDelta: 0.0081)
            hasCentered = true
        }
        camera = .camera(
            MapCamera(
                centerCoordinate: fix.coordinate,
                distance: hasCentered ? cameraDistance : 1200,
                heading: mapHeading,
                pitch: mapPitch
            )
        )
    }

    private var arrowHeading: Double? {
        guard let heading = model.headingDeg else { return nil }
        let flipped = heading + (flipDishDirection ? 180 : 0)
        return flipped - mapHeading
    }

    private func recenter() {
        following = true
        followArmed = false
        if let displayed = model.displayed {
            follow(displayed)
        } else if let fix = model.fix {
            follow(fix)
        }
    }

    private func metersBetween(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }
}

private struct DishMarker: View {
    var headingDeg: Double?

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.accentColor.opacity(0.22))
                .frame(width: 34, height: 34)
            Image(systemName: "location.north.fill")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(Color.accentColor)
                .rotationEffect(.degrees(headingDeg ?? 0))
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
        }
    }
}

private struct StatusBanner: View {
    let text: String
    var mock = false

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay {
                if mock {
                    Capsule().stroke(Color.orange.opacity(0.7), lineWidth: 1)
                }
            }
            .padding(.horizontal, 16)
    }
}

private struct ErrorBanner: View {
    let error: DishClientError
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(error.title)
                .font(.headline)
            Text(error.detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("Try again", action: retry)
                .font(.subheadline.weight(.semibold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
    }
}

private struct FixCard: View {
    let fix: DishFix?
    let isUpdating: Bool
    let gpsInhibited: Bool?
    @Binding var flipDishDirection: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                coord("Latitude", value: format(fix?.lat, digits: 6, suffix: "°"))
                coord("Longitude", value: format(fix?.lon, digits: 6, suffix: "°"))
            }
            HStack(alignment: .top) {
                coord("Altitude", value: altitudeText)
                coord("Accuracy", value: accuracyText)
            }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(updatedText(now: context.date))
                    .font(.footnote)
                    .foregroundStyle(isStale(now: context.date) ? Color.orange : Color.secondary)
            }
            if let gpsInhibited {
                Text(gpsInhibited ? "GPS inhibited" : "GPS not inhibited")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Toggle("Flip direction 180°", isOn: $flipDishDirection)
                .font(.subheadline)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, 16)
    }

    private var altitudeText: String {
        guard let altitude = fix?.altitude, altitude.isFinite else { return "—" }
        return String(format: "%.1f m", altitude)
    }

    private var accuracyText: String {
        guard let accuracy = fix?.accuracyM, accuracy.isFinite else { return "—" }
        return String(format: "± %.1f m", accuracy)
    }

    private func coord(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.monospacedDigit().weight(.semibold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func format(_ value: Double?, digits: Int, suffix: String) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.\(digits)f%@", value, suffix)
    }

    private func updatedText(now: Date) -> String {
        guard let timestamp = fix?.timestamp else {
            return isUpdating ? "Updating…" : "No fix yet"
        }
        let seconds = max(0, Int(now.timeIntervalSince(timestamp)))
        if seconds < 2 { return "Updated just now" }
        if seconds < 60 { return "Updated \(seconds)s ago" }
        return "Updated \(seconds / 60)m ago"
    }

    private func isStale(now: Date) -> Bool {
        guard let timestamp = fix?.timestamp else { return false }
        return now.timeIntervalSince(timestamp) > 2
    }
}
