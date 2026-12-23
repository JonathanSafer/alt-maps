import CoreLocation
import MapKit
import SwiftUI

struct ContentView: View {
    @StateObject private var model = LocationModel()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("flipDishDirection") private var flipDishDirection = false
    @AppStorage("panelMinimized") private var panelMinimized = false
    @State private var camera: MapCameraPosition = .automatic
    @State private var following = true
    @State private var followSpan = MKCoordinateSpan(latitudeDelta: 0.0284, longitudeDelta: 0.0284)
    @State private var hasCentered = false
    @State private var followArmed = false
    @State private var mapHeading = 0.0
    @State private var mapPitch = 0.0
    @State private var cameraDistance = 4200.0

    private let defaultDistance = 4200.0
    private let defaultSpan = MKCoordinateSpan(latitudeDelta: 0.0284, longitudeDelta: 0.0284)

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
                if hasCentered {
                    followSpan = context.region.span
                    mapHeading = context.camera.heading
                    mapPitch = context.camera.pitch
                    cameraDistance = context.camera.distance
                }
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
                if let outage = model.outage {
                    HStack {
                        OutageBadge(outage: outage)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                }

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
                    .accessibilityLabel("Home")
                }
                .padding(.horizontal, 16)

                FixCard(
                    fix: model.fix,
                    isUpdating: model.isUpdating,
                    gpsInhibited: model.gpsInhibited,
                    flipDishDirection: $flipDishDirection,
                    minimized: $panelMinimized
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
        .onChange(of: model.headingDeg) { _, _ in
            followIfLocked()
        }
        .onChange(of: flipDishDirection) { _, _ in
            followIfLocked()
        }
    }

    private func followIfLocked() {
        guard following, let displayed = model.displayed else { return }
        follow(displayed)
    }

    private func follow(_ fix: DishFix) {
        if !hasCentered {
            resetDefaultCamera()
            hasCentered = true
        }
        applyHeadingUpIfLocked()
        camera = .camera(
            MapCamera(
                centerCoordinate: fix.coordinate,
                distance: cameraDistance,
                heading: mapHeading,
                pitch: mapPitch
            )
        )
    }

    private var dishFacingHeading: Double? {
        guard let heading = model.headingDeg else { return nil }
        return heading + (flipDishDirection ? 180 : 0)
    }

    private var arrowHeading: Double? {
        guard let heading = dishFacingHeading else { return nil }
        return heading - mapHeading
    }

    private func applyHeadingUpIfLocked() {
        guard following, let heading = dishFacingHeading else { return }
        mapHeading = heading
    }

    private func recenter() {
        following = true
        followArmed = false
        resetDefaultCamera()
        hasCentered = true
        applyHeadingUpIfLocked()
        if let displayed = model.displayed {
            follow(displayed)
        } else if let fix = model.fix {
            follow(fix)
        }
    }

    private func resetDefaultCamera() {
        followSpan = defaultSpan
        cameraDistance = defaultDistance
        mapHeading = 0
        mapPitch = 0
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

private struct OutageBadge: View {
    let outage: DishOutageClock

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { context in
            Text(label(at: context.date))
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
        }
        .accessibilityLabel("Outage duration")
    }

    private func label(at now: Date) -> String {
        let seconds = outage.elapsed(at: now)
        if seconds < 60 {
            return String(format: "Outage %.1fs", seconds)
        }
        let total = Int(seconds)
        if total < 3600 {
            return String(format: "Outage %d:%02d", total / 60, total % 60)
        }
        return String(format: "Outage %d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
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
    @Binding var minimized: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: minimized ? 8 : 12) {
            header
            if minimized {
                compactSummary
            } else {
                details
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, minimized ? 10 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, 16)
        .animation(.spring(response: 0.36, dampingFraction: 0.86), value: minimized)
    }

    private var header: some View {
        HStack {
            Capsule()
                .fill(Color.secondary.opacity(0.45))
                .frame(width: 36, height: 5)
            Spacer()
            Button {
                setMinimized(!minimized)
            } label: {
                Image(systemName: minimized ? "chevron.up" : "chevron.down")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 28)
            }
            .accessibilityLabel(minimized ? "Expand panel" : "Minimize panel")
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if minimized { setMinimized(false) }
        }
        .gesture(panelDrag)
    }

    private var compactSummary: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(format(fix?.lat, digits: 5, suffix: "°"))
            Text(format(fix?.lon, digits: 5, suffix: "°"))
            Spacer()
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(updatedText(now: context.date))
                    .foregroundStyle(isStale(now: context.date) ? Color.orange : Color.secondary)
            }
        }
        .font(.subheadline.monospacedDigit().weight(.semibold))
        .contentShape(Rectangle())
        .onTapGesture { setMinimized(false) }
        .gesture(panelDrag)
    }

    private var details: some View {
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
    }

    private var panelDrag: some Gesture {
        DragGesture(minimumDistance: 12)
            .onEnded { value in
                if value.translation.height > 28 {
                    setMinimized(true)
                } else if value.translation.height < -28 {
                    setMinimized(false)
                }
            }
    }

    private func setMinimized(_ value: Bool) {
        withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
            minimized = value
        }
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
