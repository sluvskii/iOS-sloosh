import Foundation

/// Accessed under HlsProxyServer.stateLock. A listener can outlive a change of
/// film/quality, so its attempts have their own identity, separate from media.
struct HlsListenerState {
    private enum Phase { case idle, starting, ready, backoff }
    private var phase = Phase.idle
    private var attempts = 0
    private(set) var generation: UInt64 = 0
    private(set) var port: UInt16 = 0
    var readyPort: UInt16? { phase == .ready ? port : nil }

    mutating func begin(retryOf previous: UInt64? = nil) -> UInt64? {
        if let previous {
            guard phase == .backoff, generation == previous else { return nil }
        } else {
            guard phase == .idle else { return nil }
            attempts = 0
        }
        generation &+= 1
        phase = .starting
        return generation
    }

    mutating func ready(_ attempt: UInt64, port: UInt16) -> Bool {
        guard generation == attempt, phase == .starting, port != 0 else { return false }
        self.port = port
        phase = .ready
        attempts = 0
        return true
    }

    /// Keep a live item's existing port for one recovery attempt. If binding
    /// fails, let the OS allocate a free loopback port on the next attempt.
    mutating func failed(_ attempt: UInt64) -> TimeInterval? {
        guard generation == attempt, phase == .ready || phase == .starting else { return nil }
        if phase == .starting { port = 0 }
        attempts += 1
        guard attempts <= 3 else {
            phase = .idle
            return nil
        }
        phase = .backoff
        return 0.1 * Double(1 << (attempts - 1))
    }

    mutating func stop() {
        generation &+= 1
        phase = .idle
        port = 0
    }

    // Download URLs and quality options may have been built before .ready,
    // or saved while an earlier listener was active.
    func playbackURL(_ url: URL) -> URL? {
        guard let readyPort, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "http", parts.host == "127.0.0.1" || parts.host == "localhost" else { return nil }
        parts.host = "127.0.0.1"
        parts.port = Int(readyPort)
        return parts.url
    }
}

#if canImport(Network)
import Network

extension HlsListenerState {
    static func makeListener(port: NWEndpoint.Port) throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        return try NWListener(using: parameters)
    }
}
#endif
