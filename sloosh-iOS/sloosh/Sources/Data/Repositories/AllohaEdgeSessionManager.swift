import Foundation

/// Native Swift WebSocket keepalive manager for Alloha's live edge-token protocol (`v=2.1`).
/// Keeps `edge_hash` (segment `Accepts-Controls`) continuously valid and rotated throughout
/// playback and offline downloads without keeping a `WKWebView` alive in memory.
final class AllohaEdgeSessionManager: NSObject, @unchecked Sendable, URLSessionWebSocketDelegate, URLSessionDelegate {
    typealias TokenUpdateHandler = @Sendable (_ edgeHash: String, _ playlistHash: String?) -> Void

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.sloosh.ios.alloha.edgews")

    private var config: AllohaEdgeSessionConfig?
    private var onTokenUpdate: TokenUpdateHandler?
    private var session: URLSession?
    private var socketTask: URLSessionWebSocketTask?
    private var heartbeatTimer: DispatchSourceTimer?
    private var reconnectWorkItem: DispatchWorkItem?

    private var isActive = false
    private var isSocketOpen = false
    private var generation: Int = 0
    private var reconnectAttempt: Int = 0

    private var currentResolution: String = "1080"
    private var currentTrackId: String = ""
    private var currentTimeSeconds: Double = 0
    private var lastTokenReceivedAt: Date = .distantPast
    private var lastHeartbeatSentAt: Date = .distantPast
    private var lastPlaybackStartSentAt: Date = .distantPast
    private var currentTtlSeconds: Int = 60
    private var tokensReceivedCount: Int = 0
    private var playlistControlIndex: Int = 0
    private var latestEdgeHash: String?

    private var refreshWaiters: [(id: UUID, continuation: CheckedContinuation<String?, Never>)] = []

    var activeSessionIdentity: String? {
        lock.withLock { isActive ? config?.sessionIdentity : nil }
    }

    func start(
        config: AllohaEdgeSessionConfig,
        initialTime: Double = 0,
        onTokenUpdate: @escaping TokenUpdateHandler
    ) {
        let shouldReuse: Bool = lock.withLock {
            if isActive, self.config?.sessionIdentity == config.sessionIdentity {
                self.onTokenUpdate = onTokenUpdate
                self.currentTimeSeconds = max(0, initialTime)
                let changedTrack = (self.currentResolution != config.resolution)
                    || (!config.trackId.isEmpty && self.currentTrackId != config.trackId)
                self.currentResolution = config.resolution
                if !config.trackId.isEmpty {
                    self.currentTrackId = config.trackId
                }
                if changedTrack {
                    return true
                }
                return true
            }
            return false
        }

        if shouldReuse {
            sendPlaybackMessage(type: "playback_start")
            return
        }

        stop()

        let urlSessionConfig = URLSessionConfiguration.ephemeral
        urlSessionConfig.timeoutIntervalForRequest = 15
        urlSessionConfig.timeoutIntervalForResource = 0
        urlSessionConfig.waitsForConnectivity = true
        let newSession = URLSession(configuration: urlSessionConfig, delegate: self, delegateQueue: nil)

        let startGen: Int = lock.withLock {
            self.generation += 1
            self.config = config
            self.onTokenUpdate = onTokenUpdate
            self.session = newSession
            self.isActive = true
            self.isSocketOpen = false
            self.reconnectAttempt = 0
            self.currentResolution = config.resolution
            self.currentTrackId = config.trackId
            self.currentTimeSeconds = max(0, initialTime)
            self.lastTokenReceivedAt = Date()
            self.lastHeartbeatSentAt = Date()
            self.lastPlaybackStartSentAt = .distantPast
            self.currentTtlSeconds = config.refreshSeconds > 0 ? config.refreshSeconds : 60
            self.tokensReceivedCount = 0
            self.playlistControlIndex = 0
            self.latestEdgeHash = nil
            return self.generation
        }

        AppDiagnostics.shared.log(
            "[AllohaEdgeWS] Starting session (res=\(config.resolution), track=\(config.trackId.isEmpty ? "-" : config.trackId), pnw=\(config.refreshSeconds), pnc=\(config.playlistControls.count))"
        )
        startHeartbeatTimer(for: startGen)
        connectSocket(expectedGeneration: startGen, isReconnect: false)
    }

    func updatePlaybackContext(resolution: String? = nil, trackId: String? = nil, currentTime: Double? = nil) {
        let shouldSendStart: Bool = lock.withLock {
            guard isActive else { return false }
            if let currentTime, currentTime.isFinite, currentTime >= 0 {
                self.currentTimeSeconds = currentTime
            }
            var changed = false
            if let resolution, !resolution.isEmpty {
                let norm = AllohaEdgeSessionConfig.normalizedResolution(from: resolution)
                if norm != self.currentResolution {
                    self.currentResolution = norm
                    changed = true
                }
            }
            if let trackId, !trackId.isEmpty, trackId != self.currentTrackId {
                self.currentTrackId = trackId
                changed = true
            }
            return changed
        }

        if shouldSendStart {
            sendPlaybackMessage(type: "playback_start")
        }
    }

    /// On-demand recovery for unexpected HTTP 403 on a segment or playlist (e.g. after a long
    /// pause or Wi-Fi/cellular transition). Triggers `playback_start` or an immediate reconnect
    /// and awaits the next `config_update` token up to `timeout` seconds.
    func requestFreshEdgeHash(timeout: TimeInterval = 3.0) async -> String? {
        let state: (active: Bool, open: Bool, gen: Int, recentlyUpdatedHash: String?) = lock.withLock {
            guard isActive else { return (false, false, 0, nil) }
            // If another concurrent request already refreshed the token within the last 1.5s, reuse it immediately.
            if let hash = latestEdgeHash,
               tokensReceivedCount > 0,
               Date().timeIntervalSince(lastTokenReceivedAt) < 1.5 {
                return (true, isSocketOpen, generation, hash)
            }
            return (true, isSocketOpen, generation, nil)
        }

        guard state.active else { return nil }
        if let recent = state.recentlyUpdatedHash {
            return recent
        }

        let waiterId = UUID()
        return await withCheckedContinuation { continuation in
            let needsTrigger: Bool = lock.withLock {
                guard isActive, generation == state.gen else {
                    continuation.resume(returning: nil)
                    return false
                }
                let firstWaiter = refreshWaiters.isEmpty
                refreshWaiters.append((waiterId, continuation))
                return firstWaiter
            }

            if needsTrigger {
                if state.open {
                    sendPlaybackMessage(type: "playback_start")
                } else {
                    forceReconnect(expectedGeneration: state.gen)
                }
            }

            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.resolveWaiterOnTimeout(waiterId: waiterId)
            }
        }
    }

    func stop() {
        let cleanup: (URLSessionWebSocketTask?, URLSession?, DispatchSourceTimer?, DispatchWorkItem?, [(id: UUID, continuation: CheckedContinuation<String?, Never>)]) = lock.withLock {
            let wasActive = isActive
            isActive = false
            isSocketOpen = false
            generation += 1
            let task = socketTask
            let sess = session
            let timer = heartbeatTimer
            let work = reconnectWorkItem
            let waiters = refreshWaiters
            socketTask = nil
            session = nil
            heartbeatTimer = nil
            reconnectWorkItem = nil
            refreshWaiters.removeAll()
            config = nil
            onTokenUpdate = nil
            if wasActive {
                AppDiagnostics.shared.log("[AllohaEdgeWS] Stopping session (tokens=\(tokensReceivedCount))")
            }
            return (task, sess, timer, work, waiters)
        }

        cleanup.3?.cancel()
        cleanup.2?.cancel()
        cleanup.0?.cancel(with: .normalClosure, reason: nil)
        cleanup.1?.invalidateAndCancel()
        for waiter in cleanup.4 {
            waiter.continuation.resume(returning: nil)
        }
    }

    // MARK: - Connection & Heartbeat

    private func connectSocket(expectedGeneration: Int, isReconnect: Bool) {
        let prep: (URLRequest, URLSession)? = lock.withLock {
            guard isActive, generation == expectedGeneration,
                  let cfg = config,
                  let sess = session,
                  let wsUrl = cfg.websocketURL() else {
                return nil
            }
            var req = URLRequest(url: wsUrl)
            if !cfg.origin.isEmpty {
                req.setValue(cfg.origin, forHTTPHeaderField: "Origin")
            }
            if !cfg.userAgent.isEmpty {
                req.setValue(cfg.userAgent, forHTTPHeaderField: "User-Agent")
            }
            return (req, sess)
        }

        guard let (request, sess) = prep else { return }

        let oldTask: URLSessionWebSocketTask? = lock.withLock {
            guard isActive, generation == expectedGeneration else { return nil }
            let previous = socketTask
            let task = sess.webSocketTask(with: request)
            socketTask = task
            isSocketOpen = false
            task.resume()
            return previous
        }
        oldTask?.cancel(with: .goingAway, reason: nil)

        if isReconnect {
            AppDiagnostics.shared.log("[AllohaEdgeWS] Reconnecting socket (attempt=\(reconnectAttempt))")
        }
        receiveNextMessage(expectedGeneration: expectedGeneration)
    }

    private func forceReconnect(expectedGeneration: Int) {
        let taskToCancel: URLSessionWebSocketTask? = lock.withLock {
            guard isActive, generation == expectedGeneration else { return nil }
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            isSocketOpen = false
            let existing = socketTask
            socketTask = nil
            return existing
        }
        taskToCancel?.cancel(with: .goingAway, reason: nil)
        connectSocket(expectedGeneration: expectedGeneration, isReconnect: true)
    }

    private func scheduleReconnect(expectedGeneration: Int, reason: String) {
        let delay: TimeInterval? = lock.withLock {
            guard isActive, generation == expectedGeneration else { return nil }
            isSocketOpen = false
            socketTask = nil
            guard reconnectAttempt < 30 else {
                AppDiagnostics.shared.log("[AllohaEdgeWS] Max reconnect attempts reached (\(reason))")
                return nil
            }
            reconnectAttempt += 1
            let backoff = min(15.0, pow(2.0, Double(min(reconnectAttempt - 1, 4))))
            return backoff
        }
        guard let delay else { return }

        let item = DispatchWorkItem { [weak self] in
            self?.connectSocket(expectedGeneration: expectedGeneration, isReconnect: true)
        }
        lock.withLock {
            guard isActive, generation == expectedGeneration else { return }
            reconnectWorkItem?.cancel()
            reconnectWorkItem = item
        }
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func startHeartbeatTimer(for expectedGeneration: Int) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 10)
        timer.setEventHandler { [weak self] in
            self?.handleHeartbeatTick(expectedGeneration: expectedGeneration)
        }
        lock.withLock {
            heartbeatTimer?.cancel()
            heartbeatTimer = timer
        }
        timer.resume()
    }

    private func handleHeartbeatTick(expectedGeneration: Int) {
        enum TickAction {
            case none
            case sendPlaying
            case sendRefreshStart
            case forceReconnect
        }

        let action: TickAction = lock.withLock {
            guard isActive, generation == expectedGeneration, let cfg = config else { return .none }
            let now = Date()
            let refreshDelay = cfg.nextRefreshDelaySeconds(ttlSeconds: currentTtlSeconds)
            let tokenAge = now.timeIntervalSince(lastTokenReceivedAt)

            if !isSocketOpen {
                if reconnectWorkItem == nil && socketTask == nil {
                    return .forceReconnect
                }
                return .none
            }

            if tokenAge >= refreshDelay + 15 {
                return .forceReconnect
            }
            if tokenAge >= refreshDelay && now.timeIntervalSince(lastPlaybackStartSentAt) >= 8 {
                return .sendRefreshStart
            }
            if now.timeIntervalSince(lastHeartbeatSentAt) >= 25 {
                return .sendPlaying
            }
            return .none
        }

        switch action {
        case .none:
            break
        case .sendPlaying:
            sendPlaybackMessage(type: "playing")
            sendProtocolPing()
        case .sendRefreshStart:
            sendPlaybackMessage(type: "playback_start")
        case .forceReconnect:
            forceReconnect(expectedGeneration: expectedGeneration)
        }
    }

    private func sendProtocolPing() {
        let task: URLSessionWebSocketTask? = lock.withLock { isActive && isSocketOpen ? socketTask : nil }
        task?.sendPing { _ in }
    }

    private func sendPlaybackMessage(type: String) {
        let snapshot: (URLSessionWebSocketTask, String)? = lock.withLock {
            guard isActive, isSocketOpen, let task = socketTask else { return nil }
            guard let json = AllohaEdgeSessionConfig.makePlaybackMessageJSON(
                type: type,
                currentTime: currentTimeSeconds,
                resolution: currentResolution,
                trackId: currentTrackId
            ) else {
                return nil
            }
            let now = Date()
            if type == "playing" {
                lastHeartbeatSentAt = now
            } else if type == "playback_start" {
                lastPlaybackStartSentAt = now
            }
            return (task, json)
        }

        guard let (task, json) = snapshot else { return }
        task.send(.string(json)) { _ in }
    }

    private func receiveNextMessage(expectedGeneration: Int) {
        let task: URLSessionWebSocketTask? = lock.withLock {
            guard isActive, generation == expectedGeneration else { return nil }
            return socketTask
        }
        guard let task else { return }

        task.receive { [weak self] result in
            guard let self else { return }
            let stillCurrent: Bool = self.lock.withLock {
                self.isActive && self.generation == expectedGeneration && self.socketTask === task
            }
            guard stillCurrent else { return }

            switch result {
            case .success(let message):
                let text: String? = {
                    switch message {
                    case .string(let s): return s
                    case .data(let d): return String(data: d, encoding: .utf8)
                    @unknown default: return nil
                    }
                }()
                if let text {
                    self.handleIncomingText(text, expectedGeneration: expectedGeneration)
                }
                self.receiveNextMessage(expectedGeneration: expectedGeneration)

            case .failure(let error):
                self.scheduleReconnect(expectedGeneration: expectedGeneration, reason: error.localizedDescription)
            }
        }
    }

    private func handleIncomingText(_ text: String, expectedGeneration: Int) {
        guard let update = AllohaEdgeSessionConfig.parseConfigUpdate(from: text) else { return }

        let dispatch: (TokenUpdateHandler?, String?, [(id: UUID, continuation: CheckedContinuation<String?, Never>)], Int)? = lock.withLock {
            guard isActive, generation == expectedGeneration else { return nil }
            reconnectAttempt = 0
            lastTokenReceivedAt = Date()
            if update.ttlSeconds > 0 {
                currentTtlSeconds = update.ttlSeconds
            }
            tokensReceivedCount += 1
            latestEdgeHash = update.edgeHash

            let effectivePlaylistHash: String? = {
                if let explicit = update.playlistHash {
                    return explicit
                }
                guard let pnc = config?.playlistControls, !pnc.isEmpty else { return nil }
                if tokensReceivedCount > 1 {
                    playlistControlIndex = (playlistControlIndex + 1) % pnc.count
                }
                return pnc[playlistControlIndex]
            }()

            let waiters = refreshWaiters
            refreshWaiters.removeAll()
            return (onTokenUpdate, effectivePlaylistHash, waiters, tokensReceivedCount)
        }

        guard let (handler, playlistHash, waiters, count) = dispatch else { return }
        if count == 1 || count % 5 == 0 || !waiters.isEmpty {
            AppDiagnostics.shared.log("[AllohaEdgeWS] config_update #\(count) (ttl=\(update.ttlSeconds)s, waiters=\(waiters.count))")
        }
        handler?(update.edgeHash, playlistHash)
        for waiter in waiters {
            waiter.continuation.resume(returning: update.edgeHash)
        }
    }

    private func resolveWaiterOnTimeout(waiterId: UUID) {
        let waiter: (id: UUID, continuation: CheckedContinuation<String?, Never>)? = lock.withLock {
            guard let idx = refreshWaiters.firstIndex(where: { $0.id == waiterId }) else { return nil }
            return refreshWaiters.remove(at: idx)
        }
        waiter?.continuation.resume(returning: nil)
    }

    // MARK: - URLSessionWebSocketDelegate & Trust

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        let opened: Bool = lock.withLock {
            guard isActive, socketTask === webSocketTask else { return false }
            isSocketOpen = true
            reconnectAttempt = 0
            return true
        }
        if opened {
            sendPlaybackMessage(type: "playback_start")
        }
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let gen: Int? = lock.withLock {
            guard isActive, socketTask === webSocketTask else { return nil }
            return generation
        }
        if let gen {
            scheduleReconnect(expectedGeneration: gen, reason: "closeCode=\(closeCode.rawValue)")
        }
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}
