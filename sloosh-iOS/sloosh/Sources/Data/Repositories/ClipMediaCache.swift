import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Stores only complete media bodies. No playlist, request headers, account ID,
/// credentials or URL is written to disk. A key is the hex digest of the
/// account, clip, selected stream and exact segment URL.
actor ClipMediaCache {
    static let shared = ClipMediaCache(directory: FileManager.default.urls(for: .cachesDirectory,
        in: .userDomainMask)[0].appendingPathComponent("sloosh.moment-segments.v1", isDirectory: true))
    static let maxSegment = 8 * 1024 * 1024
    private let directory: URL
    private let budget: Int
    private let fm = FileManager.default
    private var generation = UUID()
    private struct Playlist {
        let data: Data
        let response: HTTPURLResponse
        let expiry: Date
    }
    private var playlists: [String: Playlist] = [:]

    init(directory: URL, budget: Int = 96 * 1024 * 1024) {
        self.directory = directory
        self.budget = budget
    }

    nonisolated static func lifetime(_ response: HTTPURLResponse, limit: TimeInterval) -> TimeInterval {
        guard response.value(forHTTPHeaderField: "Vary") != "*",
              response.value(forHTTPHeaderField: "Pragma")?.lowercased() != "no-cache" else { return 0 }
        let directives = response.value(forHTTPHeaderField: "Cache-Control")?.lowercased() ?? ""
        guard !directives.contains("no-store"), !directives.contains("no-cache") else { return 0 }
        let age = max(0, Double(response.value(forHTTPHeaderField: "Age") ?? "") ?? 0)
        for part in directives.split(separator: ",") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.first == "max-age" {
                guard pair.count == 2, let seconds = Double(pair[1]), seconds.isFinite else { return 0 }
                return min(limit, max(0, seconds - age))
            }
        }
        if let expires = response.value(forHTTPHeaderField: "Expires") {
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            guard let date = parser.date(from: expires) else { return 0 }
            return min(limit, max(0, date.timeIntervalSinceNow))
        }
        return limit
    }

    // Only the original bytes are reusable. Every new proxy must rewrite
    // loopback URLs, port, chosen voice and EXT-X-START for this particular view.
    func playlist(_ key: String) -> (Data, URLResponse)? {
        guard let entry = playlists[key], entry.expiry > Date() else {
            playlists[key] = nil
            return nil
        }
        return (entry.data, entry.response)
    }

    func rememberPlaylist(_ data: Data, response: HTTPURLResponse, key: String) {
        let ttl = Self.lifetime(response, limit: 20)
        guard ttl > 0, response.statusCode == 200, data.count <= 512 * 1024 else { return }
        playlists = playlists.filter { $0.value.expiry > Date() }
        if playlists.count >= 20, let oldest = playlists.min(by: { $0.value.expiry < $1.value.expiry }) {
            playlists[oldest.key] = nil
        }
        playlists[key] = Playlist(data: data, response: response, expiry: Date().addingTimeInterval(ttl))
    }

    struct Ticket: Sendable {
        fileprivate let file: URL
        fileprivate let generation: UUID
    }

    func lookup(_ key: String, now: Date = Date()) -> (ticket: Ticket, data: Data?)? {
        guard key.count == 64, key.allSatisfy(\.isHexDigit) else { return nil }
        let file = directory.appendingPathComponent(key)
        let ticket = Ticket(file: file, generation: generation)
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= Self.maxSegment + 64 else { return (ticket, nil) }
        guard let raw = try? Data(contentsOf: file), let end = raw.prefix(64).firstIndex(of: 10),
              let header = String(data: raw[..<end], encoding: .ascii) else {
            try? fm.removeItem(at: file)
            return (ticket, nil)
        }
        let fields = header.split(separator: " ")
        guard fields.count == 2, let expiry = Double(fields[0]), expiry > now.timeIntervalSince1970,
              let count = Int(fields[1]), count > 0, count == raw.count - end - 1 else {
            try? fm.removeItem(at: file)
            return (ticket, nil)
        }
        return (ticket, raw.suffix(count))
    }

    func store(_ data: Data, ticket: Ticket, lifetime: TimeInterval, now: Date = Date()) {
        guard ticket.generation == generation, !data.isEmpty, data.count <= Self.maxSegment,
              lifetime.isFinite, lifetime > 0 else { return }
        let expiry = now.addingTimeInterval(min(lifetime, 3600)).timeIntervalSince1970
        var payload = Data("\(expiry) \(data.count)\n".utf8)
        guard payload.count + data.count <= budget else { return }
        payload.append(data)
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            var options: Data.WritingOptions = [.atomic]
            #if os(iOS)
            options.insert(.completeFileProtection)
            #endif
            try payload.write(to: ticket.file, options: options)
            try trim()
        } catch { /* iOS may reclaim the cache or lock protected files at any time. */ }
    }

    private func trim() throws {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let urls = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        let entries = urls.compactMap { url -> (url: URL, date: Date, size: Int)? in
            guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
            return (url, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0)
        }.sorted { $0.date < $1.date }
        var total = entries.reduce(0) { $0 + $1.size }
        for (index, entry) in entries.enumerated() {
            if total <= budget && entries.count - index <= 128 && entry.date.timeIntervalSinceNow > -3600 { break }
            try fm.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    func clear() {
        generation = UUID()
        playlists.removeAll()
        try? fm.removeItem(at: directory)
    }
}

/// Accumulate opportunistically while forwarding chunks to AVPlayer. Never
/// delay delivery until the entire body arrives, or persist an incomplete range.
struct ClipSegmentCapture {
    let ticket: ClipMediaCache.Ticket
    let lifetime: TimeInterval
    private let expected: Int
    private var bytes = Data()

    init?(ticket: ClipMediaCache.Ticket, response: HTTPURLResponse) {
        let ttl = ClipMediaCache.lifetime(response, limit: 3600)
        guard ttl > 0, let length = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init),
              (1...ClipMediaCache.maxSegment).contains(length),
              response.value(forHTTPHeaderField: "Content-Encoding") == nil,
              response.mimeType?.hasPrefix("text/") != true else { return nil }
        let range = response.value(forHTTPHeaderField: "Content-Range")
        guard (response.statusCode == 200 && range == nil) ||
              (response.statusCode == 206 && range == "bytes 0-\(length - 1)/\(length)") else { return nil }
        self.ticket = ticket
        self.expected = length
        self.lifetime = ttl
    }

    mutating func append(_ chunk: Data) -> Bool {
        guard chunk.count <= expected - bytes.count else { return false }
        bytes.append(chunk)
        return true
    }

    var complete: Data? { bytes.count == expected ? bytes : nil }
}
