import Foundation
import SwiftUI

@MainActor
final class LocationModel: ObservableObject {
    @Published var fix: DishFix?
    @Published var displayed: DishFix?
    @Published var error: DishClientError?
    @Published var isUpdating = false

    private var previousFix: DishFix?
    private var pollLoop: Task<Void, Never>?
    private var displayLoop: Task<Void, Never>?
    private var inFlight = false
    private var lastSuccess: Date?
    private var firstAttempt: Date?
    private var pendingError: DishClientError?

    var statusText: String {
        if DishClient.usesMockDish {
            return "Mock dish"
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
            lastSuccess = Date()
            pendingError = nil
            error = nil
            displayed = displayedFix(at: Date())
        } catch let dishError as DishClientError {
            pendingError = dishError
            publishErrorIfSustained()
        } catch {
            pendingError = .unreachable
            publishErrorIfSustained()
        }
    }

    private func startPolling() {
        guard pollLoop == nil else { return }
        pollLoop = Task { [weak self] in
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
                    self.displayed = self.displayedFix(at: Date())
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
}
