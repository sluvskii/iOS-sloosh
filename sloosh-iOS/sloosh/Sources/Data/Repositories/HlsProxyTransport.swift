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
