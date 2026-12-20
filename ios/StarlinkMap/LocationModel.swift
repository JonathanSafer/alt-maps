import Foundation
import SwiftUI

@MainActor
final class LocationModel: ObservableObject {
    @Published var fix: DishFix?
    @Published var error: DishClientError?
    @Published var isUpdating = false

    private var loop: Task<Void, Never>?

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
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    func refresh() async {
        isUpdating = true
        defer { isUpdating = false }
        do {
            let next = try await DishClient.fetchLocation()
            fix = next
            error = nil
        } catch let dishError as DishClientError {
            error = dishError
        } catch {
            self.error = .unreachable
        }
    }
}
