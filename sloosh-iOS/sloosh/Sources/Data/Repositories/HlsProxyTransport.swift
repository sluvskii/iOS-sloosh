import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Every producer, including late direct-edge callbacks, goes through the same
/// lifetime boundary. URLSession raises an Objective-C exception (not a Swift
/// error) if a task is created after invalidation.
final class HlsProxyTransport: @unchecked Sendable {
    private final class Sessions: Sendable {
        let primary: URLSession
        let fallback: URLSession

        init(primary: URLSession, fallback: URLSession) {
            self.primary = primary
            self.fallback = fallback
        }

        deinit {
            primary.invalidateAndCancel()
            fallback.invalidateAndCancel()
        }
    }

    private let lock = NSLock()
    private var sessions: Sessions?

    init(primary: URLSession, fallback: URLSession) {
        sessions = Sessions(primary: primary, fallback: fallback)
    }

    var isOpen: Bool { lock.withLock { sessions != nil } }

    func close() {
        let previous = lock.withLock {
            let previous = sessions
            sessions = nil
            return previous
        }
        // Cancel outstanding async playlist reads now. Invalidation stays
        // deferred until every caller inside data(for:) releases its lease.
        guard let previous else { return }
        previous.primary.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
        previous.fallback.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
    }

    func clearCache() {
        lock.withLock { sessions?.primary.configuration.urlCache }?.removeAllCachedResponses()
    }

    func data(for request: URLRequest, fallback: Bool = false) async throws -> (Data, URLResponse) {
        guard let lease = lock.withLock({ sessions }) else { throw URLError(.cancelled) }
        defer { withExtendedLifetime(lease) {} }
        return try await (fallback ? lease.fallback : lease.primary).data(for: request)
    }

    func segmentTask(for request: URLRequest, fallback: Bool) -> URLSessionDataTask? {
        lock.withLock {
            guard let sessions else { return nil }
            return (fallback ? sessions.fallback : sessions.primary).dataTask(with: request)
        }
    }

    func probeTask(for request: URLRequest,
                   completion: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void) -> URLSessionDataTask? {
        lock.withLock { sessions?.fallback.dataTask(with: request, completionHandler: completion) }
    }
}

// The upstream fetch must cover the entire segment for inspection. Downstream
// AVPlayer still expects byte offsets relative to the final, safe representation.
enum InspectedAudioResponse {
    static func payload(_ data: Data, range: String?) -> Data {
        let size = data.count
        var body = data
        var status = "200 OK"
        var contentRange = ""
        if let range, range.lowercased().hasPrefix("bytes=") {
            if let bounds = bounds(String(range.dropFirst(6)), size: size) {
                status = "206 Partial Content"
                contentRange = "Content-Range: bytes \(bounds.lowerBound)-\(bounds.upperBound - 1)/\(size)\r\n"
                body = data.subdata(in: (data.startIndex + bounds.lowerBound)..<(data.startIndex + bounds.upperBound))
            } else {
                status = "416 Range Not Satisfiable"
                contentRange = "Content-Range: bytes */\(size)\r\n"
                body = Data()
            }
        }
        let header = "HTTP/1.1 \(status)\r\nContent-Type: video/MP2T\r\n\(contentRange)Content-Length: \(body.count)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
        return Data(header.utf8) + body
    }

    private static func bounds(_ value: String, size: Int) -> Range<Int>? {
        let pair = value.split(separator: "-", omittingEmptySubsequences: false)
        guard size > 0, pair.count == 2 else { return nil }
        if pair[0].isEmpty {
            guard let count = Int(pair[1]), count > 0 else { return nil }
            return max(0, size - count)..<size
        }
        guard let start = Int(pair[0]), start >= 0, start < size else { return nil }
        if pair[1].isEmpty { return start..<size }
        guard let end = Int(pair[1]), end >= start else { return nil }
        return start..<(min(end, size - 1) + 1)
    }
}
