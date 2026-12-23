import CoreLocation
import Foundation
import Network

@MainActor
final class MapCache: ObservableObject {
    @Published var styleURL: URL?
    @Published var boxBytes: Int64 = 0

    private let monitor = NWPathMonitor()
    private var online = true
    private var planetURL: URL?
    private var boxCenter: CLLocationCoordinate2D?
    private var extracting = false
    private var lastStyleKey = ""

    private let boxSideMeters = (5.0).squareRoot() * 1609.344
    private let recenterMeters = 700.0

    private var cacheDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("AltMapsMaps", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var boxURL: URL { cacheDir.appendingPathComponent("box.pmtiles") }
    private var styleFileURL: URL { cacheDir.appendingPathComponent("style.json") }

    func start() {
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                self?.online = path.status == .satisfied
                self?.publishStyle()
            }
        }
        monitor.start(queue: DispatchQueue(label: "altmaps.network"))
        if FileManager.default.fileExists(atPath: boxURL.path) {
            boxBytes = (try? FileManager.default.attributesOfItem(atPath: boxURL.path)[.size] as? Int64) ?? 0
        }
        publishStyle()
        Task {
            _ = try? await resolvePlanet()
            publishStyle()
        }
    }

    func update(around coordinate: CLLocationCoordinate2D) {
        publishStyle()
        guard online else { return }
        if let boxCenter {
            let moved = CLLocation(latitude: boxCenter.latitude, longitude: boxCenter.longitude)
                .distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
            if moved < recenterMeters, FileManager.default.fileExists(atPath: boxURL.path) {
                return
            }
        }
        Task { await refreshBox(around: coordinate) }
    }

    private func refreshBox(around coordinate: CLLocationCoordinate2D) async {
        guard !extracting else { return }
        extracting = true
        defer { extracting = false }
        do {
            let planet = try await resolvePlanet()
            let bbox = box(around: coordinate)
            let temp = cacheDir.appendingPathComponent("box.next.pmtiles")
            try await PMTilesExtractor.extract(from: planet, bbox: bbox, maxZoom: 15, to: temp)
            if FileManager.default.fileExists(atPath: boxURL.path) {
                try FileManager.default.removeItem(at: boxURL)
            }
            try FileManager.default.moveItem(at: temp, to: boxURL)
            boxCenter = coordinate
            boxBytes = (try? FileManager.default.attributesOfItem(atPath: boxURL.path)[.size] as? Int64) ?? 0
            publishStyle()
        } catch {
            return
        }
    }

    private func resolvePlanet() async throws -> URL {
        if let planetURL { return planetURL }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd"
        for daysAgo in 0..<7 {
            guard let date = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date()) else { continue }
            let stamp = formatter.string(from: date)
            guard let url = URL(string: "https://build.protomaps.com/\(stamp).pmtiles") else { continue }
            var request = URLRequest(url: url)
            request.setValue("bytes=0-126", forHTTPHeaderField: "Range")
            request.setValue("AltMaps/1.0", forHTTPHeaderField: "User-Agent")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.timeoutInterval = 8
            if let (data, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               data.starts(with: Data("PMTiles".utf8)) {
                planetURL = url
                return url
            }
        }
        let fallback = URL(string: "https://build.protomaps.com/20261222.pmtiles")!
        planetURL = fallback
        return fallback
    }

    private func box(around coordinate: CLLocationCoordinate2D) -> (minLon: Double, minLat: Double, maxLon: Double, maxLat: Double) {
        let half = boxSideMeters / 2
        let dLat = half / 111_320
        let dLon = half / (111_320 * max(0.2, cos(coordinate.latitude * .pi / 180)))
        return (
            coordinate.longitude - dLon,
            coordinate.latitude - dLat,
            coordinate.longitude + dLon,
            coordinate.latitude + dLat
        )
    }

    private func publishStyle() {
        let source = currentSource()
        let key = "\(online)-\(source)"
        guard key != lastStyleKey else { return }
        lastStyleKey = key
        guard var style = loadStyle() else { return }
        let assets = Bundle.main.resourceURL?.appendingPathComponent("MapAssets")
            ?? Bundle.main.bundleURL.appendingPathComponent("MapAssets")
        style["glyphs"] = assets.appendingPathComponent("fonts").absoluteString + "/{fontstack}/{range}.pbf"
        style["sprite"] = assets.appendingPathComponent("sprites/light").absoluteString
        if var sources = style["sources"] as? [String: Any],
           var protomaps = sources["protomaps"] as? [String: Any] {
            protomaps["url"] = source
            protomaps["attribution"] = "© OpenStreetMap"
            sources["protomaps"] = protomaps
            style["sources"] = sources
        }
        if let data = try? JSONSerialization.data(withJSONObject: style) {
            try? data.write(to: styleFileURL, options: .atomic)
            styleURL = styleFileURL
        }
    }

    private func currentSource() -> String {
        if online {
            let planet = planetURL ?? URL(string: "https://build.protomaps.com/20261222.pmtiles")!
            return "pmtiles://\(planet.absoluteString)"
        }
        if FileManager.default.fileExists(atPath: boxURL.path) {
            return "pmtiles://\(boxURL.absoluteString)"
        }
        if let overview = Bundle.main.url(forResource: "overview", withExtension: "pmtiles", subdirectory: "MapAssets")
            ?? Bundle.main.url(forResource: "overview", withExtension: "pmtiles") {
            return "pmtiles://\(overview.absoluteString)"
        }
        return "pmtiles://https://build.protomaps.com/20261222.pmtiles"
    }

    private func loadStyle() -> [String: Any]? {
        let url = Bundle.main.url(forResource: "light", withExtension: "json", subdirectory: "MapAssets")
            ?? Bundle.main.url(forResource: lightFallbackName, withExtension: "json")
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private var lightFallbackName: String { "light" }
}
