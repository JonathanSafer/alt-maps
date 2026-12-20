import MapKit
import SwiftUI

struct ContentView: View {
    @StateObject private var model = LocationModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var camera: MapCameraPosition = .automatic
    @State private var following = true
    @State private var programmaticCamera = false

    var body: some View {
        ZStack(alignment: .top) {
            Map(position: $camera) {
                if let fix = model.fix {
                    Annotation("Dish", coordinate: fix.coordinate, anchor: .center) {
                        DishMarker()
                    }
                    if let accuracy = fix.accuracyM, accuracy > 0 {
                        MapCircle(center: fix.coordinate, radius: accuracy)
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
            .onMapCameraChange(frequency: .onEnd) { _ in
                if programmaticCamera {
                    programmaticCamera = false
                    return
                }
                if model.fix != nil {
                    following = false
                }
            }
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

                FixCard(fix: model.fix, isUpdating: model.isUpdating)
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
        .onChange(of: model.fix) { _, newFix in
            guard following, let newFix else { return }
            follow(newFix)
        }
    }

    private func follow(_ fix: DishFix) {
        programmaticCamera = true
        withAnimation(.easeInOut(duration: 0.45)) {
            camera = .region(
                MKCoordinateRegion(
                    center: fix.coordinate,
                    latitudinalMeters: 900,
                    longitudinalMeters: 900
                )
            )
        }
    }

    private func recenter() {
        following = true
        if let fix = model.fix {
            follow(fix)
        }
    }
}

private struct DishMarker: View {
    var body: some View {
        ZStack {
            Circle()
                .fill(Color.accentColor.opacity(0.28))
                .frame(width: 28, height: 28)
            Circle()
                .fill(Color.accentColor)
                .frame(width: 14, height: 14)
                .overlay(Circle().stroke(.white, lineWidth: 2))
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
        return now.timeIntervalSince(timestamp) > 25
    }
}
