import CoreLocation
import Foundation
import SwiftUI

@MainActor
final class LocationModel: ObservableObject {
    @Published var fix: DishFix?
    @Published var displayed: DishFix?
    @Published var headingDeg: Double?
    @Published var gpsInhibited: Bool?
    @Published var outage: DishOutageClock?
    @Published var error: DishClientError?
    @Published var isUpdating = false

    private var previousFix: DishFix?
    private var history: [DishFix] = []
    private var orientation: DishOrientation?
    private var lastGoodHeading: Double?
    private var pollLoop: Task<Void, Never>?
    private var displayLoop: Task<Void, Never>?
    private var inFlight = false
    private var lastSuccess: Date?
    private var lastStatusAt: Date?
    private var firstAttempt: Date?
    private var pendingError: DishClientError?
    private var inhibitSentForActiveSession = false

    var statusText: String {
        if DishClient.usesMockDish {
            let phase = DishClient.mockPhase()
            if phase < 12 { return "Mock dish · azimuth" }
            if phase < 24 { return "Mock dish · flat, moving" }
            return "Mock dish · outage"
        }
        if isUpdating && fix == nil {
            return "Looking for the dish…"
        }
        return "Waiting for a fix…"
    }

    func start() {
        startPolling()
        startDisplay()
    }

    func stop() {
        pollLoop?.cancel()
        pollLoop = nil
        displayLoop?.cancel()
        displayLoop = nil
        inhibitSentForActiveSession = false
    }

    func refresh() async {
        guard !inFlight else { return }
        inFlight = true
        if firstAttempt == nil { firstAttempt = Date() }
        if fix == nil { isUpdating = true }
        defer {
            inFlight = false
            isUpdating = false
        }
        do {
            let next = try await DishClient.fetchLocation()
            previousFix = fix
            fix = next
            history.append(next)
            let cutoff = next.timestamp.addingTimeInterval(-2)
            history.removeAll { $0.timestamp < cutoff }
            lastSuccess = Date()
            pendingError = nil
            error = nil
            displayed = displayedFix(at: Date())
            await refreshOrientationIfNeeded()
        } catch let dishError as DishClientError {
            pendingError = dishError
            publishErrorIfSustained()
        } catch {
            pendingError = .unreachable
            publishErrorIfSustained()
        }
    }

    private func refreshOrientationIfNeeded() async {
        if let lastStatusAt, Date().timeIntervalSince(lastStatusAt) < 0.5 {
            return
        }
        lastStatusAt = Date()
        do {
            orientation = try await DishClient.fetchOrientation()
            gpsInhibited = orientation?.gpsInhibited
            if let active = orientation?.outage {
                outage = DishOutageClock(durationNs: active.durationNs, sampledAt: Date())
            } else {
                outage = nil
            }
        } catch {
            return
        }
    }

    private func startPolling() {
        guard pollLoop == nil else { return }
        pollLoop = Task { [weak self] in
            if let self, !DishClient.usesMockDish, !self.inhibitSentForActiveSession {
                self.inhibitSentForActiveSession = true
                try? await DishClient.inhibitGps()
            }
            while !Task.isCancelled {
                let started = ContinuousClock.now
                await self?.refresh()
                let elapsed = started.duration(to: .now)
                let remaining = Duration.milliseconds(100) - elapsed
                if remaining > .zero {
                    try? await Task.sleep(for: remaining)
                }
            }
        }
    }

    private func startDisplay() {
        guard displayLoop == nil else { return }
        displayLoop = Task { [weak self] in
            while !Task.isCancelled {
                if let self {
                    let now = Date()
                    self.displayed = self.displayedFix(at: now)
                    self.updateHeading(at: now)
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func displayedFix(at now: Date) -> DishFix? {
        guard let latest = fix else { return nil }
        guard let previous = previousFix else { return latest }
        let interval = latest.timestamp.timeIntervalSince(previous.timestamp)
        guard interval > 0.02 else { return latest }
        let renderTime = now.addingTimeInterval(-interval)
        let t = renderTime.timeIntervalSince(previous.timestamp) / interval
        if t <= 0 { return previous }
        if t >= 1 { return latest }
        return DishFix.interpolate(from: previous, to: latest, t: t)
    }

    private func updateHeading(at now: Date) {
        guard let target = resolvedHeading(at: now) else { return }
        lastGoodHeading = target
        if let current = headingDeg {
            headingDeg = current + Self.shortestDelta(from: current, to: target) * 0.18
        } else {
            headingDeg = target
        }
    }

    private func resolvedHeading(at now: Date) -> Double? {
        if let orientation, !orientation.isFlat, let azimuth = orientation.azimuthDeg, azimuth.isFinite {
            return Self.normalized(azimuth)
        }
        if orientation?.isFlat == true || orientation?.azimuthDeg == nil {
            if let motion = motionHeading(at: now) {
                return motion
            }
            return lastGoodHeading
        }
        return lastGoodHeading
    }

    private func motionHeading(at now: Date) -> Double? {
        let window = history.filter { now.timeIntervalSince($0.timestamp) <= 1.2 }
        guard let latest = window.last, let oldest = window.first else { return nil }
        guard latest.timestamp.timeIntervalSince(oldest.timestamp) >= 0.5 else { return nil }
        let start = CLLocation(latitude: oldest.lat, longitude: oldest.lon)
        let end = CLLocation(latitude: latest.lat, longitude: latest.lon)
        guard end.distance(from: start) >= 2 else { return nil }
        return Self.bearing(from: oldest, to: latest)
    }

    private func publishErrorIfSustained() {
        let now = Date()
        if let lastSuccess, now.timeIntervalSince(lastSuccess) < 1.5 {
            return
        }
        if lastSuccess == nil, let firstAttempt, now.timeIntervalSince(firstAttempt) < 2 {
            return
        }
        error = pendingError
    }

    private static func bearing(from: DishFix, to: DishFix) -> Double {
        let lat1 = from.lat * .pi / 180
        let lat2 = to.lat * .pi / 180
        let dLon = (to.lon - from.lon) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        return normalized(atan2(y, x) * 180 / .pi)
    }

    private static func shortestDelta(from: Double, to: Double) -> Double {
        var delta = (to - from).truncatingRemainder(dividingBy: 360)
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        return delta
    }

    private static func normalized(_ degrees: Double) -> Double {
        var value = degrees.truncatingRemainder(dividingBy: 360)
        if value < 0 { value += 360 }
        return value
    }
}
