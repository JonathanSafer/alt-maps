import CoreLocation
import Foundation
import Network

struct DishFix: Equatable {
    var lat: Double
    var lon: Double
    var altitude: Double?
    var accuracyM: Double?
    var timestamp: Date

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    static func interpolate(from: DishFix, to: DishFix, t: Double) -> DishFix {
        let u = min(1, max(0, t))
        return DishFix(
            lat: from.lat + (to.lat - from.lat) * u,
            lon: from.lon + (to.lon - from.lon) * u,
            altitude: lerp(from.altitude, to.altitude, u),
            accuracyM: lerp(from.accuracyM, to.accuracyM, u),
            timestamp: to.timestamp
        )
    }

    private static func lerp(_ a: Double?, _ b: Double?, _ t: Double) -> Double? {
        switch (a, b) {
        case let (x?, y?):
            return x + (y - x) * t
        case let (x?, nil):
            return x
        case let (nil, y?):
            return y
        default:
            return nil
        }
    }
}

struct DishOutage: Equatable {
    var cause: Int
    var startTimestampNs: Int64
    var durationNs: UInt64
    var didSwitch: Bool
}

struct DishOutageClock: Equatable {
    var durationNs: UInt64
    var sampledAt: Date

    func elapsed(at now: Date) -> TimeInterval {
        Double(durationNs) / 1_000_000_000 + max(0, now.timeIntervalSince(sampledAt))
    }
}

struct DishOrientation: Equatable {
    var azimuthDeg: Double?
    var elevationDeg: Double?
    var tiltDeg: Double?
    var gpsInhibited: Bool?
    var outage: DishOutage?

    var isFlat: Bool {
        if let elevationDeg, elevationDeg >= 80 { return true }
        if let tiltDeg, tiltDeg <= 10 { return true }
        return false
    }
}

enum DishClientError: Error, Equatable {
    case localNetworkDenied
    case unreachable
    case locationUnavailable
    case protocolError(String)

    var title: String {
        switch self {
        case .localNetworkDenied:
            return "Local network access is off"
        case .unreachable:
            return "Can’t reach the Starlink dish"
        case .locationUnavailable:
            return "The dish is not sharing its location"
        case .protocolError:
            return "Couldn’t read the dish response"
        }
    }

    var detail: String {
        switch self {
        case .localNetworkDenied:
            return "AltMaps needs Local Network permission to talk to the dish. Open Settings → Privacy & Security → Local Network, or Settings → AltMaps, and turn Local Network on."
        case .unreachable:
            return "Connect this iPhone to Starlink Wi‑Fi and make sure the dish is online. The dish answers at 192.168.100.1 on your local network."
        case .locationUnavailable:
            return "In the Starlink app, open Settings → Advanced → Debug Data and turn on Allow access on local network. As of May 2026 many residential plans no longer expose location; some Priority plans still do."
        case .protocolError(let message):
            return message
        }
    }
}

enum DishClient {
    static let dishHost = "192.168.100.1"
    static let dishPort: UInt16 = 9201
    static let handleURL = URL(string: "http://192.168.100.1:9201/SpaceX.API.Device.Device/Handle")!
    static let getLocationFrame = Data([0x00, 0x00, 0x00, 0x00, 0x03, 0xca, 0x3f, 0x00])
    static let getStatusFrame = Data([0x00, 0x00, 0x00, 0x00, 0x03, 0xe2, 0x3e, 0x00])
    static let inhibitGpsFrame = Data([0x00, 0x00, 0x00, 0x00, 0x05, 0xf2, 0x7d, 0x02, 0x08, 0x01])

    static var usesMockDish: Bool {
        ProcessInfo.processInfo.arguments.contains("-MockDish")
    }

    static func fetchLocation() async throws -> DishFix {
        if usesMockDish {
            return try parseGetLocationResponse(mockResponse())
        }

        let data = try await post(getLocationFrame)
        return try parseGetLocationResponse(data)
    }

    static func fetchOrientation() async throws -> DishOrientation {
        if usesMockDish {
            return try parseGetStatusResponse(mockStatusResponse())
        }
        let data = try await post(getStatusFrame)
        return try parseGetStatusResponse(data)
    }

    static func inhibitGps() async throws {
        if usesMockDish { return }
        let data = try await post(inhibitGpsFrame)
        try parseInhibitGpsResponse(data)
    }

    private static func post(_ body: Data) async throws -> Data {
        if !didProbeLocalNetwork {
            let probe = await probeLocalNetwork(timeout: 3)
            didProbeLocalNetwork = true
            if probe == .denied {
                throw DishClientError.localNetworkDenied
            }
        }

        var request = URLRequest(url: handleURL)
        request.httpMethod = "POST"
        request.setValue("application/grpc-web+proto", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "X-Grpc-Web")
        request.setValue("grpc-web-javascript/0.1", forHTTPHeaderField: "X-User-Agent")
        request.httpBody = body
        request.timeoutInterval = useLiveSession ? 1.5 : 8

        do {
            let (data, response) = try await (useLiveSession ? liveSession : startupSession).data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode), data.isEmpty {
                if http.statusCode == 401 || http.statusCode == 403 {
                    throw DishClientError.locationUnavailable
                }
                throw DishClientError.protocolError("HTTP \(http.statusCode) from the dish.")
            }
            useLiveSession = true
            return data
        } catch let error as DishClientError {
            throw error
        } catch {
            let classified = classify(error)
            if classified == .unreachable, Date().timeIntervalSince(lastPermissionProbe) > 2 {
                lastPermissionProbe = Date()
                let probe = await probeLocalNetwork(timeout: 0.4)
                if probe == .denied {
                    throw DishClientError.localNetworkDenied
                }
            }
            throw classified
        }
    }

    static func parseGetLocationResponse(_ data: Data) throws -> DishFix {
        let parsed = try parseGrpcWeb(data)
        if let status = parsed.trailers["grpc-status"], status != "0" {
            let code = Int(status) ?? -1
            let message = parsed.trailers["grpc-message"] ?? ""
            throw classifyGrpc(code: code, message: message)
        }
        guard let message = parsed.messages.first else {
            throw DishClientError.protocolError("The dish returned an empty response.")
        }

        let response = try decodeMessage(message)
        if let statusField = first(response, 2), case .bytes(let statusBytes) = statusField {
            let status = try decodeMessage(statusBytes)
            let code = first(status, 1)?.varintValue ?? 0
            let messageText = first(status, 2)?.stringValue ?? ""
            if code != 0 {
                throw classifyGrpc(code: Int(code), message: messageText)
            }
        }

        guard let locField = first(response, 1017), case .bytes(let locBytes) = locField else {
            throw DishClientError.locationUnavailable
        }
        let loc = try decodeMessage(locBytes)
        guard let llaField = first(loc, 1), case .bytes(let llaBytes) = llaField else {
            throw DishClientError.locationUnavailable
        }
        let lla = try decodeMessage(llaBytes)
        guard let lat = first(lla, 1)?.doubleValue, let lon = first(lla, 2)?.doubleValue else {
            throw DishClientError.protocolError("Could not parse latitude/longitude from the dish response.")
        }

        return DishFix(
            lat: lat,
            lon: lon,
            altitude: first(lla, 3)?.doubleValue,
            accuracyM: first(loc, 4)?.doubleValue,
            timestamp: Date()
        )
    }

    static func parseGetStatusResponse(_ data: Data) throws -> DishOrientation {
        let parsed = try parseGrpcWeb(data)
        if let status = parsed.trailers["grpc-status"], status != "0" {
            let code = Int(status) ?? -1
            let message = parsed.trailers["grpc-message"] ?? ""
            throw classifyGrpc(code: code, message: message)
        }
        guard let message = parsed.messages.first else {
            throw DishClientError.protocolError("The dish returned an empty status response.")
        }

        let response = try decodeMessage(message)
        if let statusField = first(response, 2), case .bytes(let statusBytes) = statusField {
            let status = try decodeMessage(statusBytes)
            let code = first(status, 1)?.varintValue ?? 0
            let messageText = first(status, 2)?.stringValue ?? ""
            if code != 0 {
                throw classifyGrpc(code: Int(code), message: messageText)
            }
        }

        guard let statusField = first(response, 2004), case .bytes(let statusBytes) = statusField else {
            throw DishClientError.protocolError("The dish did not include status data.")
        }
        let status = try decodeMessage(statusBytes)

        var azimuth = first(status, 1011)?.doubleValue ?? 0
        var elevation = first(status, 1012)?.doubleValue ?? 0
        var tilt: Double?
        if let alignmentField = first(status, 1027), case .bytes(let alignmentBytes) = alignmentField {
            let alignment = try decodeMessage(alignmentBytes)
            azimuth = first(alignment, 4)?.doubleValue ?? azimuth
            elevation = first(alignment, 5)?.doubleValue ?? elevation
            tilt = first(alignment, 3)?.doubleValue ?? 0
        }

        var gpsInhibited: Bool?
        if let gpsField = first(status, 1015), case .bytes(let gpsBytes) = gpsField {
            let gps = try decodeMessage(gpsBytes)
            gpsInhibited = (first(gps, 4)?.varintValue ?? 0) != 0
        }

        var outage: DishOutage?
        if let outageField = first(status, 1014), case .bytes(let outageBytes) = outageField {
            let parsed = try decodeMessage(outageBytes)
            outage = DishOutage(
                cause: Int(first(parsed, 1)?.varintValue ?? 0),
                startTimestampNs: first(parsed, 2)?.int64Value ?? 0,
                durationNs: first(parsed, 3)?.varintValue ?? 0,
                didSwitch: (first(parsed, 4)?.varintValue ?? 0) != 0
            )
        }

        return DishOrientation(
            azimuthDeg: azimuth,
            elevationDeg: elevation,
            tiltDeg: tilt,
            gpsInhibited: gpsInhibited,
            outage: outage
        )
    }

    static func parseInhibitGpsResponse(_ data: Data) throws {
        let parsed = try parseGrpcWeb(data)
        if let status = parsed.trailers["grpc-status"], status != "0" {
            let code = Int(status) ?? -1
            let message = parsed.trailers["grpc-message"] ?? ""
            throw classifyGrpc(code: code, message: message)
        }
        guard let message = parsed.messages.first else {
            throw DishClientError.protocolError("The dish returned an empty inhibit-GPS response.")
        }
        let response = try decodeMessage(message)
        if let statusField = first(response, 2), case .bytes(let statusBytes) = statusField {
            let status = try decodeMessage(statusBytes)
            let code = first(status, 1)?.varintValue ?? 0
            let messageText = first(status, 2)?.stringValue ?? ""
            if code != 0 {
                throw classifyGrpc(code: Int(code), message: messageText)
            }
        }
    }

    private static var didProbeLocalNetwork = false
    private static var useLiveSession = false
    private static var lastPermissionProbe = Date.distantPast

    private static let startupSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private static let liveSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: config)
    }()

    private enum ProbeResult {
        case reachable
        case denied
        case unknown
    }

    private static func probeLocalNetwork(timeout: TimeInterval) async -> ProbeResult {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(
                host: NWEndpoint.Host(dishHost),
                port: NWEndpoint.Port(rawValue: dishPort)!,
                using: .tcp
            )
            let lock = NSLock()
            var finished = false

            func finish(_ result: ProbeResult) {
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                connection.cancel()
                continuation.resume(returning: result)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.reachable)
                case .waiting, .failed:
                    if case .localNetworkDenied? = connection.currentPath?.unsatisfiedReason {
                        finish(.denied)
                    } else if case .failed = state {
                        finish(.unknown)
                    }
                default:
                    break
                }
            }
            connection.start(queue: DispatchQueue.global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if case .localNetworkDenied? = connection.currentPath?.unsatisfiedReason {
                    finish(.denied)
                } else {
                    finish(.unknown)
                }
            }
        }
    }

    private static func classify(_ error: Error) -> DishClientError {
        let ns = error as NSError
        let blob = ([ns.localizedDescription, ns.localizedFailureReason ?? ""] + ns.userInfo.values.map { "\($0)" })
            .joined(separator: " ")
            .lowercased()
        if blob.contains("local network") || blob.contains("localnetworkdenied") {
            return .localNetworkDenied
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .cannotConnectToHost, .timedOut, .networkConnectionLost,
                 .cannotFindHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed,
                 .cannotLoadFromNetwork:
                return .unreachable
            default:
                break
            }
        }
        return .unreachable
    }

    private static func classifyGrpc(code: Int, message: String) -> DishClientError {
        let m = message.lowercased()
        if code == 7 || m.contains("permission") || m.contains("not enabled") || m.contains("not authorised") || m.contains("not authorized") {
            return .locationUnavailable
        }
        if m.contains("not available") || m.contains("priority") || m.contains("no longer") {
            return .locationUnavailable
        }
        if code == 14 || code == 4 {
            return .unreachable
        }
        return .protocolError(message.isEmpty ? "gRPC error \(code)" : message)
    }

    private struct GrpcWebParse {
        var messages: [Data]
        var trailers: [String: String]
    }

    private static func parseGrpcWeb(_ data: Data) throws -> GrpcWebParse {
        let bytes = [UInt8](data)
        var i = 0
        var messages: [Data] = []
        var trailers: [String: String] = [:]
        while i + 5 <= bytes.count {
            let flags = bytes[i]
            let len = (Int(bytes[i + 1]) << 24) | (Int(bytes[i + 2]) << 16) | (Int(bytes[i + 3]) << 8) | Int(bytes[i + 4])
            i += 5
            if i + len > bytes.count {
                throw DishClientError.protocolError("Truncated gRPC-web frame.")
            }
            let frame = Data(bytes[i..<(i + len)])
            i += len
            if flags & 0x80 != 0 {
                let text = String(decoding: frame, as: UTF8.self)
                for line in text.split(whereSeparator: \.isNewline) {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if !key.isEmpty {
                        trailers[key] = value
                    }
                }
            } else if flags & 0x01 != 0 {
                throw DishClientError.protocolError("Compressed gRPC-web frames are not supported.")
            } else {
                messages.append(frame)
            }
        }
        return GrpcWebParse(messages: messages, trailers: trailers)
    }

    private enum ProtoValue {
        case varint(UInt64)
        case fixed64(Double)
        case bytes(Data)
        case fixed32(Float)

        var varintValue: UInt64? {
            if case .varint(let v) = self { return v }
            return nil
        }

        var int64Value: Int64? {
            if case .varint(let v) = self { return Int64(bitPattern: v) }
            return nil
        }

        var doubleValue: Double? {
            if case .fixed64(let v) = self { return v }
            if case .fixed32(let v) = self { return Double(v) }
            return nil
        }

        var stringValue: String? {
            if case .bytes(let data) = self { return String(data: data, encoding: .utf8) }
            return nil
        }
    }

    private static func decodeMessage(_ data: Data) throws -> [Int: [ProtoValue]] {
        let bytes = [UInt8](data)
        var i = 0
        var fields: [Int: [ProtoValue]] = [:]

        func push(_ field: Int, _ value: ProtoValue) {
            fields[field, default: []].append(value)
        }

        while i < bytes.count {
            let tag = try readVarint(bytes, &i)
            let field = Int(tag >> 3)
            let wire = Int(tag & 0x7)
            switch wire {
            case 0:
                push(field, .varint(try readVarint(bytes, &i)))
            case 1:
                guard i + 8 <= bytes.count else { throw DishClientError.protocolError("Truncated fixed64.") }
                var bits: UInt64 = 0
                for j in 0..<8 {
                    bits |= UInt64(bytes[i + j]) << (8 * j)
                }
                i += 8
                push(field, .fixed64(Double(bitPattern: bits)))
            case 2:
                let len = Int(try readVarint(bytes, &i))
                guard i + len <= bytes.count else { throw DishClientError.protocolError("Truncated length-delimited field.") }
                push(field, .bytes(Data(bytes[i..<(i + len)])))
                i += len
            case 5:
                guard i + 4 <= bytes.count else { throw DishClientError.protocolError("Truncated fixed32.") }
                var bits: UInt32 = 0
                for j in 0..<4 {
                    bits |= UInt32(bytes[i + j]) << (8 * j)
                }
                i += 4
                push(field, .fixed32(Float(bitPattern: bits)))
            default:
                throw DishClientError.protocolError("Unsupported protobuf wire type \(wire).")
            }
        }
        return fields
    }

    private static func readVarint(_ bytes: [UInt8], _ i: inout Int) throws -> UInt64 {
        var n: UInt64 = 0
        var shift = 0
        while i < bytes.count {
            let b = bytes[i]
            i += 1
            n |= UInt64(b & 0x7f) << shift
            if b & 0x80 == 0 { return n }
            shift += 7
            if shift > 63 { throw DishClientError.protocolError("Varint too long.") }
        }
        throw DishClientError.protocolError("Truncated varint.")
    }

    private static func first(_ fields: [Int: [ProtoValue]], _ n: Int) -> ProtoValue? {
        fields[n]?.first
    }

    static func mockPhase(_ t: TimeInterval = Date().timeIntervalSince1970) -> Double {
        t.truncatingRemainder(dividingBy: 30)
    }

    static func mockMotionTime(_ t: TimeInterval = Date().timeIntervalSince1970) -> TimeInterval {
        let phase = mockPhase(t)
        return phase >= 24 ? t - (phase - 24) : t
    }

    private static func mockResponse() -> Data {
        let t = mockMotionTime()
        let lat = 34.0128 + 0.0032 * sin(t / 4.5)
        let lon = -118.4965 + 0.0038 * cos(t / 4.5)
        let alt = 28 + 3 * sin(t / 6)
        let sigma = 2.4 + abs(sin(t / 3))

        var lla = Data()
        appendDouble(1, lat, to: &lla)
        appendDouble(2, lon, to: &lla)
        appendDouble(3, alt, to: &lla)

        var loc = Data()
        appendMessage(1, lla, to: &loc)
        appendVarintField(3, 6, to: &loc)
        appendDouble(4, sigma, to: &loc)

        var response = Data()
        appendMessage(2, Data(), to: &response)
        appendVarintField(3, 42, to: &response)
        appendMessage(1017, loc, to: &response)

        var framed = frame(response)
        framed.append(trailerFrame("grpc-status: 0\r\n"))
        return framed
    }

    private static func mockStatusResponse() -> Data {
        let t = Date().timeIntervalSince1970
        let phase = mockPhase(t)
        let tilted = phase < 12
        let azimuth = tilted ? (t * 18).truncatingRemainder(dividingBy: 360) : 0
        let elevation = tilted ? 48.0 : 88.0
        let tilt = tilted ? 42.0 : 3.0

        var alignment = Data()
        appendFloat(3, Float(tilt), to: &alignment)
        appendFloat(4, Float(azimuth), to: &alignment)
        appendFloat(5, Float(elevation), to: &alignment)

        var status = Data()
        appendFloat(1011, Float(azimuth), to: &status)
        appendFloat(1012, Float(elevation), to: &status)
        appendMessage(1027, alignment, to: &status)
        var gps = Data()
        appendVarintField(4, 1, to: &gps)
        appendMessage(1015, gps, to: &status)
        if phase >= 24 {
            var outage = Data()
            appendVarintField(1, 6, to: &outage)
            appendVarintField(3, UInt64((phase - 24) * 1_000_000_000), to: &outage)
            appendMessage(1014, outage, to: &status)
        }

        var response = Data()
        appendMessage(2, Data(), to: &response)
        appendVarintField(3, 42, to: &response)
        appendMessage(2004, status, to: &response)

        var framed = frame(response)
        framed.append(trailerFrame("grpc-status: 0\r\n"))
        return framed
    }

    private static func appendVarint(_ value: UInt64, to data: inout Data) {
        var n = value
        while n > 127 {
            data.append(UInt8((n & 0x7f) | 0x80))
            n >>= 7
        }
        data.append(UInt8(n))
    }

    private static func appendVarintField(_ field: Int, _ value: UInt64, to data: inout Data) {
        appendVarint(UInt64((field << 3) | 0), to: &data)
        appendVarint(value, to: &data)
    }

    private static func appendDouble(_ field: Int, _ value: Double, to data: inout Data) {
        appendVarint(UInt64((field << 3) | 1), to: &data)
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }

    private static func appendFloat(_ field: Int, _ value: Float, to data: inout Data) {
        appendVarint(UInt64((field << 3) | 5), to: &data)
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }

    private static func appendMessage(_ field: Int, _ payload: Data, to data: inout Data) {
        appendVarint(UInt64((field << 3) | 2), to: &data)
        appendVarint(UInt64(payload.count), to: &data)
        data.append(payload)
    }

    private static func frame(_ payload: Data) -> Data {
        var out = Data([0, 0, 0, 0, 0])
        let len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: len) { bytes in
            out.replaceSubrange(1..<5, with: bytes)
        }
        out.append(payload)
        return out
    }

    private static func trailerFrame(_ text: String) -> Data {
        let payload = Data(text.utf8)
        var out = Data([0x80, 0, 0, 0, 0])
        let len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: len) { bytes in
            out.replaceSubrange(1..<5, with: bytes)
        }
        out.append(payload)
        return out
    }
}
