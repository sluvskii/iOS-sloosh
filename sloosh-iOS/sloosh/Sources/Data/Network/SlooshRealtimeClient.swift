import Foundation
import Combine

public struct SlooshRealtimePresenceUpdate: Sendable, Equatable {
    public let uid: String
    public let isOnline: Bool
    public let lastSeenMs: Int64
}

public struct SlooshRealtimeTypingEvent: Sendable, Equatable {
    public let chatId: String
    public let senderUid: String
    public let isTyping: Bool
    public let serverNowMs: Int64
}

public struct SlooshRealtimeChatEvent {
    public let chatId: String
    public let senderUid: String
    public let peerUid: String
    public let action: String // "message" | "edit" | "delete" | "reaction" | "read"
    public let messageId: String?
    public let messageDict: [String: Any]?
    public let reactions: [String: String]?
    public let emoji: String?
    public let readUpToMs: Int64?
    public let conversationPreview: String?
    public let serverNowMs: Int64
}

public struct SlooshRealtimeChannelEvent {
    public let channelId: String
    public let postId: String
    public let action: String // "post" | "edit" | "delete" | "pin" | "reaction"
    public let actorUid: String
    public let postDict: [String: Any]?
    public let emoji: String?
    public let serverNowMs: Int64
}

public struct SlooshRealtimeWatchPartyInvite: Sendable, Equatable {
    public let partyId: String
    public let fromUid: String
    public let fromName: String
    public let mode: String // "watch" | "swipe"
    public let mediaId: String
    public let mediaType: String
    public let title: String
    public let posterUrl: String?
    public let season: Int?
    public let episode: Int?
    public let translationName: String?
    public let streamSource: String?
    public let serverNowMs: Int64
}

public struct SlooshRealtimeWatchPartySync {
    public let partyId: String
    public let roomDict: [String: Any]?
    public let playbackDict: [String: Any]
    public let mediaId: String?
    public let mediaType: String?
    public let title: String?
    public let posterUrl: String?
    public let season: Int?
    public let episode: Int?
    public let translationName: String?
    public let streamSource: String?
    public let serverNowMs: Int64
}

public struct SlooshRealtimeWatchPartyParticipant: Sendable, Equatable {
    public let partyId: String
    public let uid: String
    public let displayName: String?
    public let action: String
    public let participantUids: [String]
}

public struct SlooshRealtimeSwipeProgress: Sendable, Equatable {
    public let partyId: String
    public let voterUid: String
    public let mediaId: String
    public let votedCount: Int
    public let totalDeck: Int
}

@MainActor
public final class SlooshRealtimeClient: ObservableObject {
    public static let shared = SlooshRealtimeClient()

    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var serverClockOffsetMs: Int64 = 0

    // Publishers consumed by Repositories & UI
    public let connectedPublisher = PassthroughSubject<Void, Never>()
    public let presenceUpdatePublisher = PassthroughSubject<SlooshRealtimePresenceUpdate, Never>()
    public let typingPublisher = PassthroughSubject<SlooshRealtimeTypingEvent, Never>()
    public let chatEventPublisher = PassthroughSubject<SlooshRealtimeChatEvent, Never>()
    public let channelEventPublisher = PassthroughSubject<SlooshRealtimeChannelEvent, Never>()
    public let watchPartyInvitePublisher = PassthroughSubject<SlooshRealtimeWatchPartyInvite, Never>()
    public let watchPartyStatePublisher = PassthroughSubject<[String: Any], Never>()
    public let watchPartySyncPublisher = PassthroughSubject<SlooshRealtimeWatchPartySync, Never>()
    public let watchPartyReactionPublisher = PassthroughSubject<WatchPartyLiveReaction, Never>()
    public let watchPartyParticipantPublisher = PassthroughSubject<SlooshRealtimeWatchPartyParticipant, Never>()
    public let watchPartyClosedPublisher = PassthroughSubject<String, Never>()
    public let watchPartyNotFoundPublisher = PassthroughSubject<String, Never>()
    public let watchPartySwipeStatePublisher = PassthroughSubject<WatchPartySwipeSession, Never>()
    public let watchPartySwipeProgressPublisher = PassthroughSubject<SlooshRealtimeSwipeProgress, Never>()
    public let watchPartySwipeMatchPublisher = PassthroughSubject<(partyId: String, media: WatchPartySwipeCard), Never>()
    public let watchPartySwipeLaunchedPublisher = PassthroughSubject<(swipePartyId: String, watchPartyId: String, launchedByUid: String), Never>()

    private struct PendingOutboundFrame {
        let dict: [String: Any]
        let enqueuedAt: Date
    }

    private var webSocketTask: URLSessionWebSocketTask?
    private var activeSocketURL: URL?
    private let session: URLSession
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var clockEstimator = ServerClockOffsetEstimator()

    private var shouldStayConnected = false
    private var isConnecting = false
    private var reconnectAttempt = 0
    private var forceTokenRefreshOnNextConnect = false
    private var connectionGeneration: UInt64 = 0
    private var lastTokenRefreshAt: Date = Date()
    private var connectSentAtMs: Int64 = 0
    private var lastInboundFrameAt: Date = Date()

    private var subscribedPresenceUids: [String] = []
    private var subscribedChannelIds: [String] = []
    private var pendingOutboundFrames: [PendingOutboundFrame] = []
    private var networkCancellable: AnyCancellable?
    private var apiBaseObserver: NSObjectProtocol?
    private var gatewayRecoveryObserver: NSObjectProtocol?

    public var hasCalibratedClock: Bool {
        clockEstimator.sampleCount > 0
    }

    public var calibratedNowMs: Int64 {
        clockEstimator.calibratedNowMs()
    }

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 15
        self.session = URLSession(configuration: cfg, delegate: MoviesApiBearerRedirectDelegate(), delegateQueue: nil)

        self.networkCancellable = NetworkMonitor.shared.$reconnectGeneration
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.shouldStayConnected else { return }
                self.reconnectAttempt = 0
                if !self.isConnected {
                    self.scheduleReconnect(immediate: true)
                }
            }

        self.apiBaseObserver = NotificationCenter.default.addObserver(
            forName: .apiBaseURLDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleApiBaseURLChanged()
            }
        }

        self.gatewayRecoveryObserver = NotificationCenter.default.addObserver(
            forName: .networkGatewayDidRecover,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.shouldStayConnected, !self.isConnected else { return }
                self.reconnectAttempt = 0
                self.scheduleReconnect(immediate: true)
            }
        }
    }

    public func connectIfNeeded() {
        shouldStayConnected = true
        // openConnection returns before the server sends hello. Repeated
        // foreground/config callbacks must not replace a pending handshake.
        guard !isConnected, !isConnecting, webSocketTask == nil else { return }
        guard NetworkMonitor.shared.isConnected else { return }
        guard let user = AuthRepository.shared.currentUser, !user.isAnonymous, !user.id.isEmpty else {
            return
        }
        guard SlooshRealtimeURLPolicy.webSocketURL(fromApiBaseString: MoviesApi.activeBaseURL) != nil else {
            return
        }

        isConnecting = true
        connectionGeneration &+= 1
        let gen = connectionGeneration
        reconnectTask?.cancel()
        reconnectTask = nil

        Task { [weak self] in
            await self?.openConnection(generation: gen)
        }
    }

    public func disconnect(permanent: Bool = false) {
        connectionGeneration &+= 1
        if permanent {
            shouldStayConnected = false
            subscribedPresenceUids = []
            subscribedChannelIds = []
            pendingOutboundFrames.removeAll()
            clockEstimator.reset()
            serverClockOffsetMs = 0
        }
        reconnectTask?.cancel()
        reconnectTask = nil
        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        isConnecting = false
        activeSocketURL = nil

        if let task = webSocketTask {
            task.cancel(with: .normalClosure, reason: nil)
            webSocketTask = nil
        }
        if isConnected {
            isConnected = false
        }
    }

    private func handleApiBaseURLChanged() {
        guard shouldStayConnected else { return }
        guard let nextURL = SlooshRealtimeURLPolicy.webSocketURL(fromApiBaseString: MoviesApi.activeBaseURL) else {
            disconnect(permanent: false)
            return
        }
        if activeSocketURL == nextURL && webSocketTask != nil {
            return
        }
        disconnect(permanent: false)
        reconnectAttempt = 0
        connectIfNeeded()
    }

    private func openConnection(generation: UInt64) async {
        defer {
            if self.connectionGeneration == generation {
                self.isConnecting = false
            }
        }

        guard generation == connectionGeneration, shouldStayConnected, NetworkMonitor.shared.isConnected else { return }
        guard let user = AuthRepository.shared.currentUser, !user.isAnonymous, !user.id.isEmpty else {
            return
        }
        guard let wsUrl = SlooshRealtimeURLPolicy.webSocketURL(fromApiBaseString: MoviesApi.activeBaseURL) else {
            return
        }

        let token = await AuthRepository.shared.ensureFreshToken(force: forceTokenRefreshOnNextConnect)
        guard generation == connectionGeneration, shouldStayConnected else { return }
        forceTokenRefreshOnNextConnect = false
        guard let token, !token.isEmpty else {
            scheduleReconnect(immediate: false)
            return
        }
        lastTokenRefreshAt = Date()

        var request = URLRequest(url: wsUrl)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 12

        // Ensure previous socket is torn down before starting a fresh task
        pingTask?.cancel()
        receiveTask?.cancel()
        webSocketTask?.cancel(with: .normalClosure, reason: nil)

        let task = session.webSocketTask(with: request)
        self.webSocketTask = task
        self.activeSocketURL = wsUrl
        self.connectSentAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        self.lastInboundFrameAt = Date()
        task.resume()
        AppDiagnostics.shared.log("[Messenger] socket starting, retry=\(reconnectAttempt)")
        // The URL request timeout only covers the upgrade, not the server's
        // first application frame. On hello the regular ping loop replaces this.
        pingTask = Task { [weak self, weak task] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, let task, self.webSocketTask === task,
                  !self.isConnected else { return }
            self.handleSocketFailure(task: task, error: URLError(.timedOut))
        }

        receiveTask = Task { [weak self] in
            await self?.receiveLoop(for: task)
        }
    }

    private func receiveLoop(for task: URLSessionWebSocketTask) async {
        while !Task.isCancelled, self.webSocketTask === task {
            do {
                let message = try await task.receive()
                guard !Task.isCancelled, self.webSocketTask === task else { return }
                let text: String?
                switch message {
                case .string(let s):
                    text = s
                case .data(let d):
                    text = String(data: d, encoding: .utf8)
                @unknown default:
                    text = nil
                }
                if let text {
                    handleInboundText(text)
                }
            } catch {
                guard self.webSocketTask === task else { return }
                handleSocketFailure(task: task, error: error)
                return
            }
        }
    }

    private func handleSocketFailure(task: URLSessionWebSocketTask, error: Error) {
        guard webSocketTask === task else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        AppDiagnostics.shared.log("[Messenger] socket failure code=\((error as NSError).code) http=\(status) live=\(isConnected)")
        task.cancel(with: .goingAway, reason: nil)
        let isTransportTimeoutOrReachabilityError: Bool = {
            guard let urlErr = error as? URLError else { return false }
            switch urlErr.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .dnsLookupFailed:
                return true
            default:
                return false
            }
        }()

        if let httpResponse = (task.response as? HTTPURLResponse),
           httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            forceTokenRefreshOnNextConnect = true
        } else if (error as? URLError)?.code == .badServerResponse
            || (error as NSError).code == 401
            || (!isTransportTimeoutOrReachabilityError && reconnectAttempt >= 2) {
            forceTokenRefreshOnNextConnect = true
        }

        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask = nil
        activeSocketURL = nil
        if isConnected {
            isConnected = false
        }

        if shouldStayConnected {
            scheduleReconnect(immediate: false)
        }
    }

    private func scheduleReconnect(immediate: Bool) {
        reconnectTask?.cancel()
        guard shouldStayConnected, NetworkMonitor.shared.isConnected else { return }

        let delay: Double
        if immediate {
            delay = 0.25
        } else {
            delay = SlooshRealtimeBackoff.delaySeconds(attempt: reconnectAttempt)
            reconnectAttempt += 1
        }

        reconnectTask = Task { [weak self] in
            let ns = UInt64(delay * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled else { return }
            self?.connectIfNeeded()
        }
    }

    private func startPingLoop(for task: URLSessionWebSocketTask, intervalMs: Int) {
        pingTask?.cancel()
        let intervalSec = max(10.0, Double(intervalMs) / 1000.0)
        let staleTimeoutSec = max(50.0, intervalSec * 2.5)
        lastInboundFrameAt = Date()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(intervalSec * 1_000_000_000))
                guard !Task.isCancelled, let self, self.webSocketTask === task else { break }
                if Date().timeIntervalSince(self.lastInboundFrameAt) > staleTimeoutSec {
                    self.handleSocketFailure(task: task, error: URLError(.timedOut))
                    break
                }
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                self.sendDictionary(["type": "ping", "clientTsMs": nowMs])
                if Date().timeIntervalSince(self.lastTokenRefreshAt) >= 45 * 60 {
                    self.lastTokenRefreshAt = Date()
                    if let freshToken = await AuthRepository.shared.ensureFreshToken(force: true),
                       !freshToken.isEmpty,
                       !Task.isCancelled,
                       self.webSocketTask === task,
                       self.isConnected {
                        self.sendDictionary(["type": "auth:refresh", "token": freshToken])
                    }
                }
            }
        }
    }

    private func handleInboundText(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }
        lastInboundFrameAt = Date()

        switch type {
        case "hello":
            AppDiagnostics.shared.log("[Messenger] socket ready")
            let receiveMs = Int64(Date().timeIntervalSince1970 * 1000)
            if let serverNow = (json["serverNowMs"] as? NSNumber)?.int64Value, connectSentAtMs > 0 {
                clockEstimator.recordSample(clientSendMs: connectSentAtMs, serverNowMs: serverNow, clientReceiveMs: receiveMs)
                serverClockOffsetMs = clockEstimator.offsetMs
            }
            reconnectAttempt = 0
            if !isConnected {
                isConnected = true
            }
            if let task = webSocketTask {
                let pingMs = (json["pingIntervalMs"] as? NSNumber)?.intValue ?? 20_000
                startPingLoop(for: task, intervalMs: pingMs)
            }
            // Replay active subscriptions seamlessly after reconnect
            if !subscribedPresenceUids.isEmpty {
                sendDictionary(["type": "presence:subscribe", "uids": subscribedPresenceUids])
            }
            if !subscribedChannelIds.isEmpty {
                sendDictionary(["type": "channel:subscribe", "channelIds": subscribedChannelIds])
            }
            flushPendingOutboundFrames()
            connectedPublisher.send(())

        case "auth:refreshed":
            lastTokenRefreshAt = Date()

        case "pong":
            let receiveMs = Int64(Date().timeIntervalSince1970 * 1000)
            if let sendMs = (json["clientTsMs"] as? NSNumber)?.int64Value,
               let serverNow = (json["serverNowMs"] as? NSNumber)?.int64Value {
                clockEstimator.recordSample(clientSendMs: sendMs, serverNowMs: serverNow, clientReceiveMs: receiveMs)
                serverClockOffsetMs = clockEstimator.offsetMs
            }

        case "presence:snapshot":
            if let users = json["users"] as? [String: [String: Any]] {
                for (uid, info) in users {
                    let isOnline = (info["isOnline"] as? Bool) ?? false
                    let lastSeen = (info["lastSeenMs"] as? NSNumber)?.int64Value ?? 0
                    presenceUpdatePublisher.send(.init(uid: uid, isOnline: isOnline, lastSeenMs: lastSeen))
                }
            }

        case "presence:update":
            if let uid = json["uid"] as? String {
                let isOnline = (json["isOnline"] as? Bool) ?? false
                let lastSeen = (json["lastSeenMs"] as? NSNumber)?.int64Value ?? 0
                presenceUpdatePublisher.send(.init(uid: uid, isOnline: isOnline, lastSeenMs: lastSeen))
            }

        case "chat:typing":
            if let chatId = json["chatId"] as? String,
               let senderUid = json["senderUid"] as? String {
                let isTyping = (json["isTyping"] as? Bool) ?? false
                let serverNow = (json["serverNowMs"] as? NSNumber)?.int64Value ?? calibratedNowMs
                typingPublisher.send(.init(chatId: chatId, senderUid: senderUid, isTyping: isTyping, serverNowMs: serverNow))
            }

        case "chat:event":
            if let chatId = json["chatId"] as? String,
               let senderUid = json["senderUid"] as? String,
               let peerUid = json["peerUid"] as? String,
               let action = json["action"] as? String {
                let serverNow = (json["serverNowMs"] as? NSNumber)?.int64Value ?? calibratedNowMs
                chatEventPublisher.send(
                    SlooshRealtimeChatEvent(
                        chatId: chatId,
                        senderUid: senderUid,
                        peerUid: peerUid,
                        action: action,
                        messageId: json["messageId"] as? String,
                        messageDict: json["message"] as? [String: Any],
                        reactions: json["reactions"] as? [String: String],
                        emoji: json["emoji"] as? String,
                        readUpToMs: (json["readUpToMs"] as? NSNumber)?.int64Value,
                        conversationPreview: json["conversationPreview"] as? String,
                        serverNowMs: serverNow
                    )
                )
            }

        case "channel:event":
            if let channelId = json["channelId"] as? String,
               let postId = json["postId"] as? String,
               let action = json["action"] as? String,
               let actorUid = json["actorUid"] as? String {
                let serverNow = (json["serverNowMs"] as? NSNumber)?.int64Value ?? calibratedNowMs
                channelEventPublisher.send(
                    SlooshRealtimeChannelEvent(
                        channelId: channelId,
                        postId: postId,
                        action: action,
                        actorUid: actorUid,
                        postDict: json["post"] as? [String: Any],
                        emoji: json["emoji"] as? String,
                        serverNowMs: serverNow
                    )
                )
            }

        case "wp:invite":
            if let partyId = json["partyId"] as? String,
               let fromUid = json["fromUid"] as? String,
               let title = json["title"] as? String {
                watchPartyInvitePublisher.send(
                    SlooshRealtimeWatchPartyInvite(
                        partyId: partyId,
                        fromUid: fromUid,
                        fromName: (json["fromName"] as? String) ?? "Друг",
                        mode: (json["mode"] as? String) ?? "watch",
                        mediaId: (json["mediaId"] as? String) ?? "",
                        mediaType: (json["mediaType"] as? String) ?? "movie",
                        title: title,
                        posterUrl: json["posterUrl"] as? String,
                        season: (json["season"] as? NSNumber)?.intValue,
                        episode: (json["episode"] as? NSNumber)?.intValue,
                        translationName: json["translationName"] as? String,
                        streamSource: json["streamSource"] as? String,
                        serverNowMs: (json["serverNowMs"] as? NSNumber)?.int64Value ?? calibratedNowMs
                    )
                )
            }

        case "wp:state":
            if let room = json["room"] as? [String: Any] {
                watchPartyStatePublisher.send(room)
            }

        case "wp:sync":
            if let partyId = json["partyId"] as? String,
               let playback = json["playback"] as? [String: Any] {
                watchPartySyncPublisher.send(
                    SlooshRealtimeWatchPartySync(
                        partyId: partyId,
                        roomDict: json,
                        playbackDict: playback,
                        mediaId: json["mediaId"] as? String,
                        mediaType: json["mediaType"] as? String,
                        title: json["title"] as? String,
                        posterUrl: json["posterUrl"] as? String,
                        season: (json["season"] as? NSNumber)?.intValue,
                        episode: (json["episode"] as? NSNumber)?.intValue,
                        translationName: json["translationName"] as? String,
                        streamSource: json["streamSource"] as? String,
                        serverNowMs: (json["serverNowMs"] as? NSNumber)?.int64Value ?? calibratedNowMs
                    )
                )
            }

        case "wp:reaction":
            if let partyId = json["partyId"] as? String,
               let emoji = json["emoji"] as? String,
               let senderUid = json["senderUid"] as? String {
                let reaction = WatchPartyLiveReaction(
                    id: (json["id"] as? String) ?? UUID().uuidString,
                    partyId: partyId,
                    emoji: emoji,
                    senderUid: senderUid,
                    senderName: (json["senderName"] as? String) ?? "Друг",
                    serverNowMs: (json["serverNowMs"] as? NSNumber)?.int64Value ?? calibratedNowMs
                )
                watchPartyReactionPublisher.send(reaction)
            }

        case "wp:participant":
            if let partyId = json["partyId"] as? String,
               let uid = json["uid"] as? String,
               let action = json["action"] as? String {
                let participants = (json["participantUids"] as? [String]) ?? []
                watchPartyParticipantPublisher.send(
                    SlooshRealtimeWatchPartyParticipant(
                        partyId: partyId,
                        uid: uid,
                        displayName: json["displayName"] as? String,
                        action: action,
                        participantUids: participants
                    )
                )
            }

        case "wp:closed":
            if let partyId = json["partyId"] as? String {
                watchPartyClosedPublisher.send(partyId)
            }

        case "wp:not_found":
            if let partyId = json["partyId"] as? String {
                watchPartyNotFoundPublisher.send(partyId)
            }

        case "wp:swipe:state":
            if let session = decodeSwipeSession(from: json) {
                watchPartySwipeStatePublisher.send(session)
            }

        case "wp:swipe:progress":
            if let partyId = json["partyId"] as? String,
               let voterUid = json["voterUid"] as? String,
               let mediaId = json["mediaId"] as? String {
                watchPartySwipeProgressPublisher.send(
                    SlooshRealtimeSwipeProgress(
                        partyId: partyId,
                        voterUid: voterUid,
                        mediaId: mediaId,
                        votedCount: (json["votedCount"] as? NSNumber)?.intValue ?? 0,
                        totalDeck: (json["totalDeck"] as? NSNumber)?.intValue ?? 0
                    )
                )
            }

        case "wp:swipe:match":
            if let partyId = json["partyId"] as? String,
               let cardDict = json["matchedMedia"] as? [String: Any],
               let cardData = try? JSONSerialization.data(withJSONObject: cardDict),
               let card = try? JSONDecoder().decode(WatchPartySwipeCard.self, from: cardData) {
                watchPartySwipeMatchPublisher.send((partyId: partyId, media: card))
            }

        case "wp:swipe:launched":
            if let swipePartyId = json["swipePartyId"] as? String,
               let watchPartyId = json["watchPartyId"] as? String {
                let launchedByUid = (json["launchedByUid"] as? String) ?? ""
                watchPartySwipeLaunchedPublisher.send((
                    swipePartyId: swipePartyId,
                    watchPartyId: watchPartyId,
                    launchedByUid: launchedByUid
                ))
            }

        default:
            break
        }
    }

    private func decodeSwipeSession(from json: [String: Any]) -> WatchPartySwipeSession? {
        guard let partyId = json["partyId"] as? String,
              let hostUid = json["hostUid"] as? String,
              let swipeDict = json["swipe"] as? [String: Any] else {
            return nil
        }
        let participants = (json["participantUids"] as? [String]) ?? []
        var merged = swipeDict
        merged["partyId"] = partyId
        merged["hostUid"] = hostUid
        merged["participantUids"] = participants
        guard let data = try? JSONSerialization.data(withJSONObject: merged),
              let session = try? JSONDecoder().decode(WatchPartySwipeSession.self, from: data) else {
            return nil
        }
        return session
    }

    private func flushPendingOutboundFrames() {
        guard isConnected, !pendingOutboundFrames.isEmpty else { return }
        let cutoff = Date().addingTimeInterval(-10)
        let queued = pendingOutboundFrames.filter { $0.enqueuedAt >= cutoff }
        pendingOutboundFrames.removeAll()
        for item in queued {
            sendDictionary(item.dict, queueIfDisconnected: false)
        }
    }

    private func sendDictionary(_ dict: [String: Any], queueIfDisconnected: Bool = false) {
        guard isConnected, let task = webSocketTask else {
            if queueIfDisconnected && shouldStayConnected {
                let cutoff = Date().addingTimeInterval(-10)
                pendingOutboundFrames.removeAll { $0.enqueuedAt < cutoff }
                if pendingOutboundFrames.count >= 16 {
                    pendingOutboundFrames.removeFirst(pendingOutboundFrames.count - 15)
                }
                pendingOutboundFrames.append(PendingOutboundFrame(dict: dict, enqueuedAt: Date()))
                connectIfNeeded()
            }
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        task.send(.string(text)) { [weak self, weak task] error in
            guard let error else { return }
            Task { @MainActor [weak self] in
                guard let self, let task, self.webSocketTask === task else { return }
                if (error as? URLError)?.code != .cancelled {
                    self.handleSocketFailure(task: task, error: error)
                }
            }
        }
    }

    // MARK: - Presence & Messenger Outbound Helpers

    public func subscribePresence(uids: [String]) {
        let incoming = uids.filter { !$0.isEmpty }
        guard !incoming.isEmpty else { return }
        var seen = Set(subscribedPresenceUids)
        var added = false
        var merged = subscribedPresenceUids
        for uid in incoming where !seen.contains(uid) {
            seen.insert(uid)
            merged.append(uid)
            added = true
        }
        guard added else { return }
        if merged.count > 100 {
            merged = Array(merged.suffix(100))
        }
        subscribedPresenceUids = merged
        sendDictionary(["type": "presence:subscribe", "uids": merged])
    }

    public func queryPresence(uids: [String]) {
        let normalized = Array(Set(uids.filter { !$0.isEmpty }))
        guard !normalized.isEmpty else { return }
        sendDictionary(["type": "presence:query", "uids": normalized])
    }

    public func subscribeChannels(ids: [String]) {
        let incoming = ids.filter { !$0.isEmpty }
        guard !incoming.isEmpty else { return }
        var seen = Set(subscribedChannelIds)
        var added = false
        var merged = subscribedChannelIds
        for chId in incoming where !seen.contains(chId) {
            seen.insert(chId)
            merged.append(chId)
            added = true
        }
        guard added else { return }
        if merged.count > 60 {
            merged = Array(merged.suffix(60))
        }
        subscribedChannelIds = merged
        sendDictionary(["type": "channel:subscribe", "channelIds": merged])
    }

    public func sendTyping(chatId: String, peerUid: String, isTyping: Bool) {
        sendDictionary([
            "type": "chat:typing",
            "chatId": chatId,
            "peerUid": peerUid,
            "isTyping": isTyping
        ])
    }

    public func sendChatEvent(
        chatId: String,
        peerUid: String,
        action: String,
        messageId: String? = nil,
        message: ChatMessage? = nil,
        reactions: [String: String]? = nil,
        emoji: String? = nil,
        readUpToMs: Int64? = nil,
        conversationPreview: String? = nil
    ) {
        var payload: [String: Any] = [
            "type": "chat:event",
            "chatId": chatId,
            "peerUid": peerUid,
            "action": action
        ]
        if let messageId { payload["messageId"] = messageId }
        if let message,
           let encoded = try? JSONEncoder().encode(message),
           let dict = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] {
            payload["message"] = dict
        }
        if let reactions { payload["reactions"] = reactions }
        if let emoji { payload["emoji"] = emoji }
        if let readUpToMs { payload["readUpToMs"] = readUpToMs }
        if let conversationPreview { payload["conversationPreview"] = conversationPreview }
        sendDictionary(payload, queueIfDisconnected: true)
    }

    public func sendChannelEvent(
        channelId: String,
        postId: String,
        action: String,
        post: ChannelPost? = nil,
        emoji: String? = nil
    ) {
        var payload: [String: Any] = [
            "type": "channel:event",
            "channelId": channelId,
            "postId": postId,
            "action": action
        ]
        if let post,
           let encoded = try? JSONEncoder().encode(post),
           let dict = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any] {
            payload["post"] = dict
        }
        if let emoji { payload["emoji"] = emoji }
        sendDictionary(payload, queueIfDisconnected: true)
    }

    // MARK: - Watch Party 2.0 Outbound Helpers

    public func createWatchPartyRoom(
        _ session: WatchPartySession,
        invitedGuestUid: String? = nil,
        swipePartyId: String? = nil
    ) {
        var payload: [String: Any] = [
            "type": "wp:create",
            "partyId": session.id,
            "hostName": session.hostName,
            "mediaId": session.mediaId,
            "mediaType": session.mediaType,
            "title": session.title,
            "positionSec": session.playback.positionSec,
            "isPlaying": session.playback.isPlaying,
            "playbackRate": session.playback.speed
        ]
        if let guestUid = invitedGuestUid ?? session.guestUid, !guestUid.isEmpty {
            payload["guestUid"] = guestUid
        }
        if let swipePartyId, !swipePartyId.isEmpty {
            payload["swipePartyId"] = swipePartyId
        }
        if let posterUrl = session.posterUrl { payload["posterUrl"] = posterUrl }
        if let season = session.season { payload["season"] = season }
        if let episode = session.episode { payload["episode"] = episode }
        if let translationName = session.translationName { payload["translationName"] = translationName }
        if let streamSource = session.streamSource { payload["streamSource"] = streamSource }
        sendDictionary(payload, queueIfDisconnected: true)
    }

    public func joinWatchPartyRoom(partyId: String, displayName: String) {
        sendDictionary([
            "type": "wp:join",
            "partyId": partyId,
            "displayName": displayName
        ], queueIfDisconnected: true)
    }

    public func syncWatchPartyRoom(
        partyId: String,
        actionType: String,
        isPlaying: Bool,
        positionSec: Double,
        playbackRate: Float,
        scheduledStartMs: Int64? = nil,
        season: Int? = nil,
        episode: Int? = nil,
        translationName: String? = nil,
        streamSource: String? = nil,
        actorName: String? = nil
    ) {
        var payload: [String: Any] = [
            "type": "wp:sync",
            "partyId": partyId,
            "actionType": actionType,
            "isPlaying": isPlaying,
            "positionSec": positionSec,
            "playbackRate": playbackRate
        ]
        if let scheduledStartMs { payload["scheduledStartMs"] = scheduledStartMs }
        if let season { payload["season"] = season }
        if let episode { payload["episode"] = episode }
        if let translationName { payload["translationName"] = translationName }
        if let streamSource { payload["streamSource"] = streamSource }
        if let actorName { payload["actorName"] = actorName }
        sendDictionary(payload, queueIfDisconnected: actionType != "heartbeat")
    }

    public func sendWatchPartyReaction(partyId: String, emoji: String, senderName: String) {
        sendDictionary([
            "type": "wp:reaction",
            "partyId": partyId,
            "emoji": emoji,
            "senderName": senderName
        ])
    }

    public func leaveWatchPartyRoom(partyId: String, closeParty: Bool) {
        sendDictionary([
            "type": "wp:leave",
            "partyId": partyId,
            "closeParty": closeParty
        ], queueIfDisconnected: true)
    }

    // MARK: - Watch Party Swipe Room Outbound Helpers

    public func createSwipeRoom(
        partyId: String,
        guestUid: String?,
        hostName: String,
        category: WatchPartySwipeCategory,
        deck: [WatchPartySwipeCard] = []
    ) {
        var payload: [String: Any] = [
            "type": "wp:swipe:create",
            "partyId": partyId,
            "hostName": hostName,
            "category": category.rawValue
        ]
        if let guestUid, !guestUid.isEmpty { payload["guestUid"] = guestUid }
        if !deck.isEmpty,
           let encoded = try? JSONEncoder().encode(deck),
           let arr = try? JSONSerialization.jsonObject(with: encoded) as? [[String: Any]] {
            payload["deck"] = arr
        }
        sendDictionary(payload, queueIfDisconnected: true)
    }

    public func joinSwipeRoom(partyId: String) {
        sendDictionary([
            "type": "wp:swipe:join",
            "partyId": partyId
        ], queueIfDisconnected: true)
    }

    public func voteSwipeCard(partyId: String, mediaId: String, liked: Bool) {
        sendDictionary([
            "type": "wp:swipe:vote",
            "partyId": partyId,
            "mediaId": mediaId,
            "liked": liked
        ], queueIfDisconnected: true)
    }

    public func resetSwipeRoom(partyId: String, category: WatchPartySwipeCategory) {
        sendDictionary([
            "type": "wp:swipe:reset",
            "partyId": partyId,
            "category": category.rawValue
        ], queueIfDisconnected: true)
    }
}
