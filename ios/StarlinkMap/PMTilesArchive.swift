import Foundation
import zlib

enum PMTilesError: Error {
    case invalidArchive
    case truncated
    case http(Int)
    case compression
}

struct PMTilesHeader {
    var rootOffset: UInt64
    var rootLength: UInt64
    var metadataOffset: UInt64
    var metadataLength: UInt64
    var leafOffset: UInt64
    var leafLength: UInt64
    var tileOffset: UInt64
    var tileLength: UInt64
    var addressedTiles: UInt64
    var tileEntries: UInt64
    var tileContents: UInt64
    var clustered: Bool
    var internalCompression: UInt8
    var tileCompression: UInt8
    var tileType: UInt8
    var minZoom: UInt8
    var maxZoom: UInt8
    var minLonE7: Int32
    var minLatE7: Int32
    var maxLonE7: Int32
    var maxLatE7: Int32
    var centerZoom: UInt8
    var centerLonE7: Int32
    var centerLatE7: Int32
}

struct PMTilesEntry {
    var tileID: UInt64
    var offset: UInt64
    var length: UInt32
    var runLength: UInt32
}

enum GzipCodec {
    static func decompress(_ data: Data) throws -> Data {
        if data.count >= 2 && data[data.startIndex] == 0x1f && data[data.startIndex + 1] == 0x8b {
            return try inflate(data, windowBits: 15 + 32)
        }
        return data
    }

    static func compress(_ data: Data) throws -> Data {
        try deflate(data, windowBits: 15 + 16)
    }

    private static func inflate(_ data: Data, windowBits: Int32) throws -> Data {
        var stream = z_stream()
        var status = inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { throw PMTilesError.compression }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunk = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        try data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { throw PMTilesError.compression }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(data.count)
            repeat {
                let written: Int = try buffer.withUnsafeMutableBytes { outRaw in
                    stream.next_out = outRaw.bindMemory(to: UInt8.self).baseAddress
                    stream.avail_out = uInt(chunk)
                    status = zlib.inflate(&stream, Z_NO_FLUSH)
                    if status != Z_OK && status != Z_STREAM_END { throw PMTilesError.compression }
                    return chunk - Int(stream.avail_out)
                }
                output.append(buffer, count: written)
            } while status != Z_STREAM_END
        }
        return output
    }

    private static func deflate(_ data: Data, windowBits: Int32) throws -> Data {
        var stream = z_stream()
        var status = deflateInit2_(&stream, Z_BEST_COMPRESSION, Z_DEFLATED, windowBits, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { throw PMTilesError.compression }
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunk = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        try data.withUnsafeBytes { raw in
            stream.next_in = UnsafeMutablePointer<UInt8>(mutating: raw.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = uInt(data.count)
            repeat {
                let written: Int = try buffer.withUnsafeMutableBytes { outRaw in
                    stream.next_out = outRaw.bindMemory(to: UInt8.self).baseAddress
                    stream.avail_out = uInt(chunk)
                    status = zlib.deflate(&stream, Z_FINISH)
                    if status != Z_OK && status != Z_STREAM_END { throw PMTilesError.compression }
                    return chunk - Int(stream.avail_out)
                }
                output.append(buffer, count: written)
            } while status != Z_STREAM_END
        }
        return output
    }
}

enum PMTilesCodec {
    static func parseHeader(_ data: Data) throws -> PMTilesHeader {
        guard data.count >= 127, String(data: data.prefix(7), encoding: .utf8) == "PMTiles", data[7] == 3 else {
            throw PMTilesError.invalidArchive
        }
        return PMTilesHeader(
            rootOffset: u64(data, 8),
            rootLength: u64(data, 16),
            metadataOffset: u64(data, 24),
            metadataLength: u64(data, 32),
            leafOffset: u64(data, 40),
            leafLength: u64(data, 48),
            tileOffset: u64(data, 56),
            tileLength: u64(data, 64),
            addressedTiles: u64(data, 72),
            tileEntries: u64(data, 80),
            tileContents: u64(data, 88),
            clustered: data[96] == 1,
            internalCompression: data[97],
            tileCompression: data[98],
            tileType: data[99],
            minZoom: data[100],
            maxZoom: data[101],
            minLonE7: i32(data, 102),
            minLatE7: i32(data, 106),
            maxLonE7: i32(data, 110),
            maxLatE7: i32(data, 114),
            centerZoom: data[118],
            centerLonE7: i32(data, 119),
            centerLatE7: i32(data, 123)
        )
    }

    static func serializeHeader(_ header: PMTilesHeader) -> Data {
        var data = Data(count: 127)
        data.replaceSubrange(0..<7, with: Data("PMTiles".utf8))
        data[7] = 3
        put64(&data, 8, header.rootOffset)
        put64(&data, 16, header.rootLength)
        put64(&data, 24, header.metadataOffset)
        put64(&data, 32, header.metadataLength)
        put64(&data, 40, header.leafOffset)
        put64(&data, 48, header.leafLength)
        put64(&data, 56, header.tileOffset)
        put64(&data, 64, header.tileLength)
        put64(&data, 72, header.addressedTiles)
        put64(&data, 80, header.tileEntries)
        put64(&data, 88, header.tileContents)
        data[96] = header.clustered ? 1 : 0
        data[97] = header.internalCompression
        data[98] = header.tileCompression
        data[99] = header.tileType
        data[100] = header.minZoom
        data[101] = header.maxZoom
        put32(&data, 102, UInt32(bitPattern: header.minLonE7))
        put32(&data, 106, UInt32(bitPattern: header.minLatE7))
        put32(&data, 110, UInt32(bitPattern: header.maxLonE7))
        put32(&data, 114, UInt32(bitPattern: header.maxLatE7))
        data[118] = header.centerZoom
        put32(&data, 119, UInt32(bitPattern: header.centerLonE7))
        put32(&data, 123, UInt32(bitPattern: header.centerLatE7))
        return data
    }

    static func deserializeEntries(_ data: Data, compression: UInt8) throws -> [PMTilesEntry] {
        let raw = compression == 2 ? try GzipCodec.decompress(data) : data
        var i = 0
        let count = Int(try readVarint(raw, &i))
        var entries = Array(repeating: PMTilesEntry(tileID: 0, offset: 0, length: 0, runLength: 0), count: count)
        var last: UInt64 = 0
        for n in 0..<count {
            last += try readVarint(raw, &i)
            entries[n].tileID = last
        }
        for n in 0..<count {
            entries[n].runLength = UInt32(try readVarint(raw, &i))
        }
        for n in 0..<count {
            entries[n].length = UInt32(try readVarint(raw, &i))
        }
        for n in 0..<count {
            let value = try readVarint(raw, &i)
            if n > 0 && value == 0 {
                entries[n].offset = entries[n - 1].offset + UInt64(entries[n - 1].length)
            } else {
                entries[n].offset = value - 1
            }
        }
        return entries
    }

    static func serializeEntries(_ entries: [PMTilesEntry], compression: UInt8) throws -> Data {
        var raw = Data()
        writeVarint(UInt64(entries.count), to: &raw)
        var last: UInt64 = 0
        for entry in entries {
            writeVarint(entry.tileID - last, to: &raw)
            last = entry.tileID
        }
        for entry in entries { writeVarint(UInt64(entry.runLength), to: &raw) }
        for entry in entries { writeVarint(UInt64(entry.length), to: &raw) }
        for (index, entry) in entries.enumerated() {
            if index > 0 && entry.offset == entries[index - 1].offset + UInt64(entries[index - 1].length) {
                writeVarint(0, to: &raw)
            } else {
                writeVarint(entry.offset + 1, to: &raw)
            }
        }
        return compression == 2 ? try GzipCodec.compress(raw) : raw
    }

    static func findTile(_ entries: [PMTilesEntry], tileID: UInt64) -> PMTilesEntry? {
        var low = 0
        var high = entries.count - 1
        while low <= high {
            let mid = (low + high) >> 1
            if tileID > entries[mid].tileID {
                low = mid + 1
            } else if tileID < entries[mid].tileID {
                high = mid - 1
            } else {
                return entries[mid]
            }
        }
        guard high >= 0 else { return nil }
        let entry = entries[high]
        if entry.runLength == 0 { return entry }
        if tileID - entry.tileID < UInt64(entry.runLength) { return entry }
        return nil
    }

    static func tileID(z: Int, x: Int, y: Int) -> UInt64 {
        var acc = ((UInt64(1) << (z * 2)) - 1) / 3
        guard z > 0 else { return acc }
        var n = z - 1
        var xx = UInt32(x)
        var yy = UInt32(y)
        var s = UInt32(1) << n
        while s > 0 {
            let rx = s & xx
            let ry = s & yy
            acc += UInt64((3 * rx) ^ ry) << n
            (xx, yy) = rotate(s, xx, yy, rx, ry)
            n -= 1
            s >>= 1
        }
        return acc
    }

    static func tileXY(lon: Double, lat: Double, z: Int) -> (Int, Int) {
        let n = 1 << z
        let x = Int((lon + 180) / 360 * Double(n))
        let clamped = min(max(lat, -85.05112878), 85.05112878)
        let latRad = clamped * .pi / 180
        let y = Int((1 - log(tan(latRad) + 1 / cos(latRad)) / .pi) / 2 * Double(n))
        return (min(max(x, 0), n - 1), min(max(y, 0), n - 1))
    }

    private static func rotate(_ n: UInt32, _ x: UInt32, _ y: UInt32, _ rx: UInt32, _ ry: UInt32) -> (UInt32, UInt32) {
        if ry == 0 {
            var xx = x
            var yy = y
            if rx != 0 {
                xx = n - 1 - xx
                yy = n - 1 - yy
            }
            return (yy, xx)
        }
        return (x, y)
    }

    private static func u64(_ data: Data, _ offset: Int) -> UInt64 {
        data.subdata(in: offset..<(offset + 8)).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian }
    }

    private static func i32(_ data: Data, _ offset: Int) -> Int32 {
        Int32(bitPattern: data.subdata(in: offset..<(offset + 4)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian })
    }

    private static func put64(_ data: inout Data, _ offset: Int, _ value: UInt64) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.replaceSubrange(offset..<(offset + 8), with: $0) }
    }

    private static func put32(_ data: inout Data, _ offset: Int, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
    }

    private static func readVarint(_ data: Data, _ i: inout Int) throws -> UInt64 {
        var n: UInt64 = 0
        var shift = 0
        while i < data.count {
            let b = data[i]
            i += 1
            n |= UInt64(b & 0x7f) << shift
            if b & 0x80 == 0 { return n }
            shift += 7
            if shift > 63 { throw PMTilesError.truncated }
        }
        throw PMTilesError.truncated
    }

    private static func writeVarint(_ value: UInt64, to data: inout Data) {
        var n = value
        while n >= 0x80 {
            data.append(UInt8((n & 0x7f) | 0x80))
            n >>= 7
        }
        data.append(UInt8(n))
    }
}

enum PMTilesExtractor {
    static func extract(from source: URL, bbox: (minLon: Double, minLat: Double, maxLon: Double, maxLat: Double), maxZoom: Int, to destination: URL) async throws {
        let headerData = try await read(source, offset: 0, length: 127)
        let header = try PMTilesCodec.parseHeader(headerData)
        let root = try PMTilesCodec.deserializeEntries(try await read(source, offset: header.rootOffset, length: header.rootLength), compression: header.internalCompression)
        var leaves: [String: [PMTilesEntry]] = [:]

        func lookup(_ tileID: UInt64) async throws -> PMTilesEntry? {
            guard let entry = PMTilesCodec.findTile(root, tileID: tileID) else { return nil }
            if entry.runLength > 0 { return entry }
            let key = "\(entry.offset):\(entry.length)"
            if leaves[key] == nil {
                let data = try await read(source, offset: header.leafOffset + entry.offset, length: UInt64(entry.length))
                leaves[key] = try PMTilesCodec.deserializeEntries(data, compression: header.internalCompression)
            }
            return PMTilesCodec.findTile(leaves[key] ?? [], tileID: tileID)
        }

        var wanted: [UInt64] = []
        let zoomMax = min(maxZoom, Int(header.maxZoom))
        for z in Int(header.minZoom)...zoomMax {
            let (x0, y1) = PMTilesCodec.tileXY(lon: bbox.minLon, lat: bbox.minLat, z: z)
            let (x1, y0) = PMTilesCodec.tileXY(lon: bbox.maxLon, lat: bbox.maxLat, z: z)
            for x in min(x0, x1)...max(x0, x1) {
                for y in min(y0, y1)...max(y0, y1) {
                    wanted.append(PMTilesCodec.tileID(z: z, x: x, y: y))
                }
            }
        }
        wanted.sort()

        var resolved: [(UInt64, PMTilesEntry)] = []
        for tileID in wanted {
            if let entry = try await lookup(tileID), entry.runLength > 0 {
                resolved.append((tileID, entry))
            }
        }

        var blobs: [String: Data] = [:]
        for (_, entry) in resolved {
            let key = "\(entry.offset):\(entry.length)"
            if blobs[key] == nil {
                blobs[key] = try await read(source, offset: header.tileOffset + entry.offset, length: UInt64(entry.length))
            }
        }

        var tileData = Data()
        var placed: [String: UInt64] = [:]
        var entries: [PMTilesEntry] = []
        for (tileID, entry) in resolved {
            let key = "\(entry.offset):\(entry.length)"
            if placed[key] == nil {
                placed[key] = UInt64(tileData.count)
                tileData.append(blobs[key] ?? Data())
            }
            entries.append(PMTilesEntry(tileID: tileID, offset: placed[key] ?? 0, length: entry.length, runLength: 1))
        }

        let metadata = try await read(source, offset: header.metadataOffset, length: header.metadataLength)
        let rootBytes = try PMTilesCodec.serializeEntries(entries, compression: 2)
        var outHeader = header
        outHeader.rootOffset = 127
        outHeader.rootLength = UInt64(rootBytes.count)
        outHeader.metadataOffset = 127 + UInt64(rootBytes.count)
        outHeader.metadataLength = UInt64(metadata.count)
        outHeader.leafOffset = outHeader.metadataOffset + outHeader.metadataLength
        outHeader.leafLength = 0
        outHeader.tileOffset = outHeader.leafOffset
        outHeader.tileLength = UInt64(tileData.count)
        outHeader.addressedTiles = UInt64(entries.count)
        outHeader.tileEntries = UInt64(entries.count)
        outHeader.tileContents = UInt64(placed.count)
        outHeader.clustered = true
        outHeader.internalCompression = 2
        outHeader.minZoom = header.minZoom
        outHeader.maxZoom = UInt8(zoomMax)
        outHeader.minLonE7 = Int32((bbox.minLon * 10_000_000).rounded())
        outHeader.minLatE7 = Int32((bbox.minLat * 10_000_000).rounded())
        outHeader.maxLonE7 = Int32((bbox.maxLon * 10_000_000).rounded())
        outHeader.maxLatE7 = Int32((bbox.maxLat * 10_000_000).rounded())
        outHeader.centerLonE7 = Int32((((bbox.minLon + bbox.maxLon) / 2) * 10_000_000).rounded())
        outHeader.centerLatE7 = Int32((((bbox.minLat + bbox.maxLat) / 2) * 10_000_000).rounded())

        var output = PMTilesCodec.serializeHeader(outHeader)
        output.append(rootBytes)
        output.append(metadata)
        output.append(tileData)
        try output.write(to: destination, options: .atomic)
    }

    private static func read(_ source: URL, offset: UInt64, length: UInt64) async throws -> Data {
        if source.isFileURL {
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: Int(length)), data.count == Int(length) else {
                throw PMTilesError.truncated
            }
            return data
        }
        var request = URLRequest(url: source)
        request.setValue("bytes=\(offset)-\(offset + length - 1)", forHTTPHeaderField: "Range")
        request.setValue("AltMaps/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw PMTilesError.http(http.statusCode)
        }
        guard data.count == Int(length) else { throw PMTilesError.truncated }
        return data
    }
}
