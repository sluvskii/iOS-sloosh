import Foundation
import SwiftUI
import Combine
import AVFoundation

public struct WatchPartySwipePresentation: Identifiable, Equatable {
    public let id: String
    public let partyId: String?
    public let peerUser: SlooshUser?
    public let category: WatchPartySwipeCategory

    public init(partyId: String?, peerUser: SlooshUser?, category: WatchPartySwipeCategory = .all) {
        self.id = partyId ?? "new_\(peerUser?.id ?? UUID().uuidString)"
        self.partyId = partyId
        self.peerUser = peerUser
        self.category = category
    }
}

@MainActor
public final class WatchPartyRepository: ObservableObject {
    public static let shared = WatchPartyRepository()

    // MARK: - Published Properties

    @Published public private(set) var activeSession: WatchPartySession? = nil
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var peerUser: SlooshUser? = nil
    @Published public private(set) var isHost: Bool = false
    @Published public private(set) var isJoiningParty: Bool = false
    @Published public private(set) var lastStatusToast: String? = nil
    @Published public private(set) var liveReactions: [WatchPartyLiveReaction] = []
    @Published public private(set) var activeSwipeSession: WatchPartySwipeSession? = nil
    @Published public private(set) var swipePeerVotedCount: Int = 0
    @Published public private(set) var swipeRoomClosedMessage: String? = nil
    @Published public private(set) var isLaunchingMatchedSwipeParty: Bool = false
    @Published public var incomingInvite: WatchPartyInvitePayload? = nil
    @Published var activePartyPlayerConfig: PlayerConfig? = nil
    @Published public var pendingSwipeRoomPresentation: WatchPartySwipePresentation? = nil

    // Callback hooks for PlayerViewModel
    public var onRemotePlay: (() -> Void)?
    public var onRemotePause: (() -> Void)?
    public var onRemoteSeek: ((Double) -> Void)?
    public var onRemoteRateChange: ((Float) -> Void)?
    public var onRemoteSpeedChange: ((Float) -> Void)?
    public var onRemoteEpisodeChange: ((Int, Int) -> Void)?
    public var onRemoteVoiceoverChange: ((String) -> Void)?
    public var onSessionEnded: (() -> Void)?
    public var localPlaybackTimeProvider: (() -> Double)?

    // MARK: - Private State

    private var observationGeneration: UUID?
    private var realtimeStreamTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    private var toastDismissTask: Task<Void, Never>?
    private var wsCancellables = Set<AnyCancellable>()
    private var isApplyingRemoteAction: Bool = false
    private var lastProcessedPlaybackUpdatedAtMs: Int64 = 0
    private var lastProcessedWsPlaybackSeq: Int = 0
    private var swipeRoomLaunching: Bool = false
    private var pendingSwipeInvite: (peer: SlooshUser, party: WatchPartySession)?
    private var activeSwipeContextPartyId: String? {
        didSet {
            if pendingSwipeInvite?.party.id != activeSwipeContextPartyId {
                pendingSwipeInvite = nil
            }
        }
    }
    private var lastHardSeekTime: Date = .distantPast
    private var lastDriftEvaluationTime: Date = .distantPast
    private var smoothedDrift: Double = 0.0
    private var lastRateChangeTime: Date = .distantPast
    private var currentAppliedRate: Float = 1.0
    private let databaseBaseURL = "https://sloosh-77434-default-rtdb.firebaseio.com"

    // MARK: - Server Clock Synchronization (NTP compensation)
    private static let httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return formatter
    }()

    public private(set) var serverClockOffsetMs: Int64 = 0
    public private(set) var peerClockOffsetMs: Int64 = 0

    public func syncServerTime(from response: URLResponse?) {
        guard let httpResp = response as? HTTPURLResponse,
              let dateStr = (httpResp.allHeaderFields["Date"] ?? httpResp.allHeaderFields["date"]) as? String,
              let serverDate = Self.httpDateFormatter.date(from: dateStr) else {
            return
        }
        let serverMs = Int64(serverDate.timeIntervalSince1970 * 1000)
        let localMs = Int64(Date().timeIntervalSince1970 * 1000)
        let offset = serverMs - localMs
        // Coarse correction: HTTP Date header has only 1-second resolution (no milliseconds).
        // Modern iOS devices are NTP-synchronized via Apple servers (< 15ms accuracy).
        // Only apply coarse correction if device clock is wildly off (> 2.0s) due to manual user clock settings.
        // Truncating milliseconds when device is already accurate would destroy sub-frame sync.
        if abs(offset) > 2000 {
            if self.serverClockOffsetMs == 0 {
                self.serverClockOffsetMs = offset
            } else {
                self.serverClockOffsetMs = (self.serverClockOffsetMs * 3 + offset) / 4
            }
        }
    }

    public var calibratedNowMs: Int64 {
        let rt = SlooshRealtimeClient.shared
        if rt.isConnected && rt.hasCalibratedClock {
            return rt.calibratedNowMs
        }
        let localMs = Int64(Date().timeIntervalSince1970 * 1000)
        return localMs + serverClockOffsetMs + peerClockOffsetMs
    }

    private init() {
        bindRealtimeHub()
    }

    private func bindRealtimeHub() {
        let rt = SlooshRealtimeClient.shared

        rt.connectedPublisher
            .sink { [weak self] _ in
                guard let self else { return }
                if let session = self.activeSession, self.isConnected {
                    rt.joinWatchPartyRoom(partyId: session.id, displayName: self.currentUserName)
                }
                if let swipe = self.activeSwipeSession {
                    rt.joinSwipeRoom(partyId: swipe.partyId)
                }
            }
            .store(in: &wsCancellables)

        rt.watchPartyStatePublisher
            .sink { [weak self] roomDict in
                self?.handleWsRoomState(roomDict)
            }
            .store(in: &wsCancellables)

        rt.watchPartySyncPublisher
            .sink { [weak self] syncEvent in
                self?.handleWsPlaybackSync(syncEvent)
            }
            .store(in: &wsCancellables)

        rt.watchPartyReactionPublisher
            .sink { [weak self] reaction in
                guard let self else { return }
                guard self.activeSession?.id == reaction.partyId else { return }
                self.appendLiveReaction(reaction)
            }
            .store(in: &wsCancellables)

        rt.watchPartyParticipantPublisher
            .sink { [weak self] evt in
                guard let self else { return }
                if var swipe = self.activeSwipeSession, swipe.partyId == evt.partyId {
                    if evt.action == "joined" {
                        if !swipe.participantUids.contains(evt.uid) {
                            swipe.participantUids.append(evt.uid)
                        }
                        self.activeSwipeSession = swipe
                    } else if evt.action == "left" {
                        swipe.participantUids.removeAll { $0 == evt.uid }
                        self.activeSwipeSession = swipe
                    }
                    return
                }
                guard let current = self.activeSession, current.id == evt.partyId else { return }
                if evt.action == "joined" && evt.uid != self.currentUserId {
                    if self.isHost && current.guestUid == nil {
                        let gName = evt.displayName ?? self.peerUser?.displayTitle ?? "Друг"
                        self.activeSession?.guestUid = evt.uid
                        self.activeSession?.guestName = gName
                        self.showToast("\(gName) подключился к просмотру")
                    }
                } else if evt.action == "left" && evt.uid != self.currentUserId {
                    let gName = evt.displayName ?? self.peerUser?.displayTitle ?? "Друг"
                    self.showToast("\(gName) вышел из просмотра")
                }
            }
            .store(in: &wsCancellables)

        rt.watchPartyClosedPublisher
            .sink { [weak self] closedPartyId in
                guard let self else { return }
                if self.activeSession?.id == closedPartyId {
                    self.showToast("Совместный просмотр завершён")
                    self.finishLocalSession(partyId: closedPartyId, closeParty: false)
                }
                if self.activeSwipeSession?.partyId == closedPartyId
                    || self.activeSwipeContextPartyId == closedPartyId
                    || self.pendingSwipeRoomPresentation?.partyId == closedPartyId {
                    self.pendingSwipeInvite = nil
                    self.activeSwipeSession = nil
                    self.swipeRoomClosedMessage = "Комната выбора закрыта"
                }
            }
            .store(in: &wsCancellables)

        rt.watchPartyNotFoundPublisher
            .sink { [weak self] missingPartyId in
                guard let self else { return }
                if let session = self.activeSession, session.id == missingPartyId, self.isHost {
                    rt.createWatchPartyRoom(
                        session,
                        invitedGuestUid: self.peerUser?.id ?? session.guestUid
                    )
                    return
                }
                if self.activeSwipeSession?.partyId == missingPartyId
                    || self.activeSwipeContextPartyId == missingPartyId
                    || self.pendingSwipeRoomPresentation?.partyId == missingPartyId {
                    self.pendingSwipeInvite = nil
                    self.activeSwipeSession = nil
                    self.swipeRoomClosedMessage = "Комната выбора больше не активна"
                }
            }
            .store(in: &wsCancellables)

        rt.watchPartyInvitePublisher
            .sink { [weak self] invite in
                self?.handleWsIncomingInvite(invite)
            }
            .store(in: &wsCancellables)

        rt.watchPartySwipeStatePublisher
            .sink { [weak self] swipeSession in
                guard let self else { return }
                if let expected = self.activeSwipeContextPartyId, expected != swipeSession.partyId {
                    return
                }
                self.swipeRoomClosedMessage = nil
                if swipeSession.votes.isEmpty {
                    self.swipePeerVotedCount = 0
                }
                self.activeSwipeSession = swipeSession
                // The chat invitation must not race the server's first deck fetch.
                // Consume it once, even if a reconnect replays the same state.
                if let invite = self.pendingSwipeInvite,
                   invite.party.id == swipeSession.partyId,
                   invite.party.hostUid == swipeSession.hostUid,
                   swipeSession.hostUid == self.currentUserId {
                    self.pendingSwipeInvite = nil
                    Task { @MainActor [weak self] in
                        guard self?.currentUserId == invite.party.hostUid else { return }
                        _ = await MessengerRepository.shared.sendWatchPartyInvite(
                            toPeerUser: invite.peer, party: invite.party, mode: "swipe"
                        )
                    }
                }
                if let launchedId = swipeSession.launchedPartyId, !launchedId.isEmpty,
                   self.activeSession == nil,
                   !self.swipeRoomLaunching,
                   !self.isJoiningParty {
                    Task { @MainActor [weak self] in
                        await self?.joinLaunchedSwipeWatchParty(watchPartyId: launchedId, peerUid: swipeSession.hostUid)
                    }
                }
            }
            .store(in: &wsCancellables)

        rt.watchPartySwipeProgressPublisher
            .sink { [weak self] progress in
                guard let self, self.activeSwipeSession?.partyId == progress.partyId else { return }
                if progress.voterUid != self.currentUserId {
                    self.swipePeerVotedCount = progress.votedCount
                }
            }
            .store(in: &wsCancellables)

        rt.watchPartySwipeMatchPublisher
            .sink { [weak self] match in
                guard let self, var current = self.activeSwipeSession, current.partyId == match.partyId else { return }
                current.status = "matched"
                current.matchedMedia = match.media
                self.activeSwipeSession = current
                SlooshHaptics.success()
            }
            .store(in: &wsCancellables)

        rt.watchPartySwipeLaunchedPublisher
            .sink { [weak self] evt in
                guard let self else { return }
                guard self.activeSwipeSession?.partyId == evt.swipePartyId
                    || self.activeSwipeContextPartyId == evt.swipePartyId
                    || self.pendingSwipeRoomPresentation?.partyId == evt.swipePartyId else {
                    return
                }
                if var swipe = self.activeSwipeSession, swipe.partyId == evt.swipePartyId {
                    swipe.launchedPartyId = evt.watchPartyId
                    self.activeSwipeSession = swipe
                }
                guard evt.launchedByUid != self.currentUserId else { return }
                guard self.activeSession == nil, !self.swipeRoomLaunching, !self.isJoiningParty else { return }
                Task { @MainActor [weak self] in
                    await self?.joinLaunchedSwipeWatchParty(watchPartyId: evt.watchPartyId, peerUid: evt.launchedByUid)
                }
            }
            .store(in: &wsCancellables)
    }

    private func handleWsRoomState(_ roomDict: [String: Any]) {
        guard let partyId = roomDict["partyId"] as? String else { return }
        guard activeSession?.id == partyId else { return }
        if let playbackDict = roomDict["playback"] as? [String: Any] {
            let sync = SlooshRealtimeWatchPartySync(
                partyId: partyId,
                roomDict: roomDict,
                playbackDict: playbackDict,
                mediaId: roomDict["mediaId"] as? String,
                mediaType: roomDict["mediaType"] as? String,
                title: roomDict["title"] as? String,
                posterUrl: roomDict["posterUrl"] as? String,
                season: (roomDict["season"] as? NSNumber)?.intValue,
                episode: (roomDict["episode"] as? NSNumber)?.intValue,
                translationName: roomDict["translationName"] as? String,
                streamSource: roomDict["streamSource"] as? String,
                serverNowMs: (roomDict["updatedAtMs"] as? NSNumber)?.int64Value ?? calibratedNowMs
            )
            handleWsPlaybackSync(sync)
        }
    }

    private func handleWsPlaybackSync(_ evt: SlooshRealtimeWatchPartySync) {
        guard var current = activeSession, current.id == evt.partyId else { return }
        let p = evt.playbackDict
        let rawAction = (p["actionType"] as? String) ?? "play"
        let mappedAction: WatchPartyActionType = {
            switch rawAction {
            case "pause": return .pause
            case "seek": return .seek
            case "rate": return .changeSpeed
            case "episode": return .changeEpisode
            case "voiceover": return .changeVoiceover
            case "switch_media": return .switchMedia
            default: return .play
            }
        }()

        let updatedByUid = (p["updatedByUid"] as? String) ?? ""
        if updatedByUid == currentUserId { return }

        let wsSeq = (p["seq"] as? NSNumber)?.intValue ?? 0
        if wsSeq > 0 {
            if wsSeq <= lastProcessedWsPlaybackSeq { return }
            lastProcessedWsPlaybackSeq = wsSeq
        }

        let newPlayback = WatchPartyPlayback(
            isPlaying: (p["isPlaying"] as? Bool) ?? current.playback.isPlaying,
            positionSec: (p["positionSec"] as? NSNumber)?.doubleValue ?? current.playback.positionSec,
            updatedAtMs: (p["updatedAtMs"] as? NSNumber)?.int64Value ?? evt.serverNowMs,
            lastActionByUid: updatedByUid,
            lastActionByName: (p["updatedByName"] as? String) ?? "Друг",
            actionType: mappedAction,
            actionTargetTime: (p["positionSec"] as? NSNumber)?.doubleValue,
            scheduledStartMs: (p["scheduledStartMs"] as? NSNumber)?.int64Value,
            speed: (p["playbackRate"] as? NSNumber)?.floatValue ?? current.playback.speed
        )

        if let s = evt.season { current.season = s }
        if let e = evt.episode { current.episode = e }
        if let tr = evt.translationName { current.translationName = tr }
        if let src = evt.streamSource { current.streamSource = src }
        if let mid = evt.mediaId, !mid.isEmpty { current.mediaId = mid }
        if let mtype = evt.mediaType, !mtype.isEmpty { current.mediaType = mtype }
        if let t = evt.title, !t.isEmpty { current.title = t }
        if let poster = evt.posterUrl { current.posterUrl = poster }
        current.playback = newPlayback
        current.updatedAtMs = newPlayback.updatedAtMs
        processRemoteSessionUpdate(current, wsSeq: wsSeq > 0 ? wsSeq : nil)
    }

    private func handleWsIncomingInvite(_ invite: SlooshRealtimeWatchPartyInvite) {
        guard let myId = AuthRepository.shared.currentUser?.id, invite.fromUid != myId else { return }
        let chatId = MessengerRepository.shared.getOrCreateChatId(peerUserId: invite.fromUid)
        let senderPeer = MessengerRepository.shared.conversations.first(where: { $0.peerUser.id == invite.fromUid })?.peerUser
            ?? SlooshUser(id: invite.fromUid, displayName: invite.fromName, tag: nil, avatarUrl: nil)

        if invite.mode == "swipe" {
            ToastManager.shared.showMessengerNotification(
                dedupeKey: "watch_party_swipe_\(invite.partyId)",
                senderName: invite.fromName,
                preview: "Предлагает подобрать фильм вдвоём",
                badgeText: "Выбор",
                avatar: ToastAvatar(
                    source: senderPeer.avatarUrl,
                    fallbackText: invite.fromName,
                    isChannel: false,
                    isOnline: true
                ),
                priority: .urgent,
                duration: 9.0,
                actionLabel: "Открыть",
                action: { [weak self] in
                    self?.swipeRoomClosedMessage = nil
                    self?.pendingSwipeRoomPresentation = WatchPartySwipePresentation(
                        partyId: invite.partyId,
                        peerUser: senderPeer
                    )
                }
            )
        } else {
            if activeSession?.id == invite.partyId
                || activeSwipeSession?.launchedPartyId == invite.partyId
                || isLaunchingMatchedSwipeParty {
                return
            }
            let notificationKey = "sloosh_watch_party_notified_\(myId)"
            var notified = UserDefaults.standard.dictionary(forKey: notificationKey) ?? [:]
            let bumpTs = max(invite.serverNowMs, Int64(Date().timeIntervalSince1970 * 1000) + serverClockOffsetMs)
            notified[chatId] = NSNumber(value: bumpTs)
            UserDefaults.standard.set(notified, forKey: notificationKey)

            ToastManager.shared.showMessengerNotification(
                dedupeKey: "watch_party_\(invite.partyId)",
                senderName: invite.fromName,
                preview: "Приглашает смотреть «\(invite.title)»",
                badgeText: "Вместе",
                avatar: ToastAvatar(
                    source: senderPeer.avatarUrl,
                    fallbackText: invite.fromName,
                    isChannel: false,
                    isOnline: true
                ),
                priority: .urgent,
                duration: 8.0,
                actionLabel: "Войти",
                action: { [weak self] in
                    self?.acceptInviteFromChat(partyId: invite.partyId, chatId: chatId)
                }
            )
        }
    }

    public func sendReaction(_ emoji: String) {
        guard let session = activeSession, isConnected else { return }
        let trimmed = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let rx = WatchPartyLiveReaction(
            partyId: session.id,
            emoji: trimmed,
            senderUid: currentUserId,
            senderName: currentUserName,
            serverNowMs: calibratedNowMs
        )
        appendLiveReaction(rx)
        SlooshRealtimeClient.shared.sendWatchPartyReaction(
            partyId: session.id,
            emoji: trimmed,
            senderName: currentUserName
        )
    }

    private func appendLiveReaction(_ reaction: WatchPartyLiveReaction) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.78)) {
            liveReactions.append(reaction)
            if liveReactions.count > 12 {
                liveReactions.removeFirst(liveReactions.count - 12)
            }
        }
        let targetId = reaction.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                self.liveReactions.removeAll { $0.id == targetId }
            }
        }
    }

    // MARK: - Watch Party Swipe Room (Quick-Pick Together)

    public func openNewSwipeRoom(with peer: SlooshUser, category: WatchPartySwipeCategory = .all) {
        activeSwipeSession = nil
        activeSwipeContextPartyId = nil
        swipeRoomClosedMessage = nil
        swipePeerVotedCount = 0
        pendingSwipeRoomPresentation = WatchPartySwipePresentation(partyId: nil, peerUser: peer, category: category)
    }

    public func startSwipeRoom(with peer: SlooshUser, category: WatchPartySwipeCategory = .all) {
        guard let user = AuthRepository.shared.currentUser else { return }
        let partyId = "wps_\(UUID().uuidString.prefix(10).lowercased())"
        activeSwipeSession = nil
        activeSwipeContextPartyId = partyId
        swipeRoomClosedMessage = nil
        swipePeerVotedCount = 0
        let chatId = MessengerRepository.shared.getOrCreateChatId(peerUserId: peer.id)
        let placeholderPlayback = WatchPartyPlayback(
            isPlaying: false,
            positionSec: 0,
            updatedAtMs: calibratedNowMs,
            lastActionByUid: user.id,
            lastActionByName: currentUserName,
            actionType: .pause
        )
        let stubSession = WatchPartySession(
            id: partyId,
            chatId: chatId,
            hostUid: user.id,
            hostName: currentUserName,
            mediaId: "swipe_pending",
            mediaType: "movie",
            title: "Подбор фильма",
            playback: placeholderPlayback
        )
        pendingSwipeInvite = (peer, stubSession)
        SlooshRealtimeClient.shared.connectIfNeeded()
        SlooshRealtimeClient.shared.createSwipeRoom(
            partyId: partyId,
            guestUid: peer.id,
            hostName: currentUserName,
            category: category
        )
    }

    public func joinSwipeRoom(partyId: String) {
        if activeSwipeSession?.partyId != partyId {
            activeSwipeSession = nil
        }
        activeSwipeContextPartyId = partyId
        swipeRoomClosedMessage = nil
        swipePeerVotedCount = 0
        SlooshRealtimeClient.shared.connectIfNeeded()
        SlooshRealtimeClient.shared.joinSwipeRoom(partyId: partyId)
    }

    public func clearSwipeRoomState(partyId: String? = nil) {
        if let partyId, let current = activeSwipeSession?.partyId, current != partyId {
            return
        }
        activeSwipeSession = nil
        activeSwipeContextPartyId = nil
        swipeRoomClosedMessage = nil
        swipePeerVotedCount = 0
    }

    public func voteSwipeCard(partyId: String, mediaId: String, liked: Bool) {
        if var session = activeSwipeSession, session.partyId == partyId {
            var cardVotes = session.votes[mediaId] ?? [:]
            cardVotes[currentUserId] = liked
            session.votes[mediaId] = cardVotes
            activeSwipeSession = session
        }
        SlooshRealtimeClient.shared.voteSwipeCard(partyId: partyId, mediaId: mediaId, liked: liked)
    }

    public func resetSwipeRoom(partyId: String, category: WatchPartySwipeCategory) {
        swipePeerVotedCount = 0
        SlooshRealtimeClient.shared.resetSwipeRoom(partyId: partyId, category: category)
    }

    public func launchMatchedWatchParty(card: WatchPartySwipeCard, peer: SlooshUser?) async {
        guard !swipeRoomLaunching, !isJoiningParty else { return }
        swipeRoomLaunching = true
        isLaunchingMatchedSwipeParty = true
        isJoiningParty = true
        defer {
            swipeRoomLaunching = false
            isLaunchingMatchedSwipeParty = false
            isJoiningParty = false
        }

        let targetPeer = peer ?? peerUser ?? {
            if let swipe = activeSwipeSession,
               let otherUid = swipe.participantUids.first(where: { $0 != currentUserId }) {
                return MessengerRepository.shared.conversations.first(where: { $0.peerUser.id == otherUid })?.peerUser
                    ?? SlooshUser(id: otherUid, displayName: "Друг", tag: nil, avatarUrl: nil)
            }
            return nil
        }()

        // If peer already launched the Watch Party for this match, join it cleanly instead of creating a second one.
        if let existingLaunchedId = activeSwipeSession?.launchedPartyId, !existingLaunchedId.isEmpty {
            let cid = targetPeer.map { MessengerRepository.shared.getOrCreateChatId(peerUserId: $0.id) }
            if let joined = await joinSession(chatId: cid, partyId: existingLaunchedId),
               let config = await WatchPartyPlayerResolver.resolveConfig(for: joined) {
                await presentLaunchedWatchPartyConfig(config)
                return
            }
        }

        guard let targetPeer else {
            showToast("Не удалось определить собеседника для совместного просмотра")
            return
        }

        let preferredSourceRaw = UserDefaults.standard.string(forKey: "preferredStreamSource") ?? MediaStreamSource.source1.rawValue
        let draftPlayback = WatchPartyPlayback(
            isPlaying: false,
            positionSec: 0,
            updatedAtMs: calibratedNowMs,
            lastActionByUid: currentUserId,
            lastActionByName: currentUserName,
            actionType: .pause,
            actionTargetTime: 0
        )
        let draftSession = WatchPartySession(
            id: "draft",
            hostUid: currentUserId,
            hostName: currentUserName,
            mediaId: card.id,
            mediaType: card.mediaType,
            title: card.title,
            posterUrl: card.posterUrl,
            season: card.mediaType == "tv" ? 1 : nil,
            episode: card.mediaType == "tv" ? 1 : nil,
            streamSource: preferredSourceRaw,
            playback: draftPlayback
        )

        guard let preResolved = await WatchPartyPlayerResolver.resolveConfig(for: draftSession) else {
            showToast("Не удалось подобрать видеопоток для «\(card.title)»")
            return
        }

        // Re-check after async resolution in case peer launched the party concurrently.
        if let existingLaunchedId = activeSwipeSession?.launchedPartyId, !existingLaunchedId.isEmpty {
            let cid = MessengerRepository.shared.getOrCreateChatId(peerUserId: targetPeer.id)
            if let joined = await joinSession(chatId: cid, partyId: existingLaunchedId),
               let joinedConfig = await WatchPartyPlayerResolver.resolveConfig(for: joined) {
                await presentLaunchedWatchPartyConfig(joinedConfig)
                return
            }
        }

        let sourceSwipePartyId = activeSwipeSession?.partyId
        let resolvedSourceRaw = preResolved.source == .source2 ? "source2" : "source1"
        guard let created = await createSession(
            mediaId: card.id,
            mediaType: card.mediaType,
            title: card.title,
            posterUrl: card.posterUrl,
            season: preResolved.season,
            episode: preResolved.episode,
            translationId: nil,
            translationName: preResolved.voiceover,
            streamSource: resolvedSourceRaw,
            currentPosition: 0,
            isPlaying: true,
            invitee: targetPeer,
            swipePartyId: sourceSwipePartyId
        ) else {
            showToast("Не удалось запустить совместный просмотр")
            return
        }

        // If backend redirected our swipePartyId launch onto peer's already-created Watch Party, follow it cleanly.
        if let redirectedId = activeSwipeSession?.launchedPartyId,
           !redirectedId.isEmpty,
           redirectedId != created.id {
            leaveSession()
            let cid = MessengerRepository.shared.getOrCreateChatId(peerUserId: targetPeer.id)
            if let joined = await joinSession(chatId: cid, partyId: redirectedId),
               let joinedConfig = await WatchPartyPlayerResolver.resolveConfig(for: joined) {
                await presentLaunchedWatchPartyConfig(joinedConfig)
                return
            }
        }

        let finalConfig = WatchPartyPlayerResolver.applyingPlayback(from: created, to: preResolved)
        await presentLaunchedWatchPartyConfig(finalConfig)
    }

    private func joinLaunchedSwipeWatchParty(watchPartyId: String, peerUid: String) async {
        guard !swipeRoomLaunching, !isJoiningParty, activeSession == nil else { return }
        swipeRoomLaunching = true
        isLaunchingMatchedSwipeParty = true
        isJoiningParty = true
        defer {
            swipeRoomLaunching = false
            isLaunchingMatchedSwipeParty = false
            isJoiningParty = false
        }

        let cid = !peerUid.isEmpty ? MessengerRepository.shared.getOrCreateChatId(peerUserId: peerUid) : nil
        for attempt in 0..<2 {
            if let joined = await joinSession(chatId: cid, partyId: watchPartyId),
               let config = await WatchPartyPlayerResolver.resolveConfig(for: joined) {
                await presentLaunchedWatchPartyConfig(config)
                return
            }
            if attempt == 0 {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func presentLaunchedWatchPartyConfig(_ config: PlayerConfig) async {
        let hadSheetPresented = (pendingSwipeRoomPresentation != nil)
        self.activeSwipeSession = nil
        self.activeSwipeContextPartyId = nil
        self.swipeRoomClosedMessage = nil
        self.pendingSwipeRoomPresentation = nil
        if hadSheetPresented {
            // Allow UIKit sheet dismissal transition to settle so fullScreenCover presentation is never dropped
            try? await Task.sleep(nanoseconds: 420_000_000)
        }
        self.activePartyPlayerConfig = config
    }

    // MARK: - Helpers

    private var scheduledPlayTask: Task<Void, Never>?

    private var authQueryParam: String {
        guard let token = AuthRepository.shared.currentUser?.idToken, !token.isEmpty else {
            return ""
        }
        return "?auth=\(token)"
    }

    private func freshAuthQueryParam(force: Bool = false) async -> String {
        guard let token = await AuthRepository.shared.ensureFreshToken(force: force), !token.isEmpty else {
            return authQueryParam
        }
        return "?auth=\(token)"
    }

    private var currentUserId: String {
        AuthRepository.shared.currentUser?.id ?? "anonymous"
    }

    private var currentUserName: String {
        let name = AuthRepository.shared.currentUser?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let name, !name.isEmpty { return name }
        let email = AuthRepository.shared.currentUser?.email?.components(separatedBy: "@").first
        if let email, !email.isEmpty { return email }
        return isHost ? "Хост" : "Друг"
    }

    // MARK: - Toast Banner

    public func showToast(_ text: String) {
        toastDismissTask?.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
            self.lastStatusToast = text
        }
        toastDismissTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !Task.isCancelled {
                withAnimation(.easeOut(duration: 0.25)) {
                    self.lastStatusToast = nil
                }
            }
        }
    }

    // MARK: - Create Session (Host)

    public func createSession(
        mediaId: String,
        mediaType: String,
        title: String,
        posterUrl: String?,
        season: Int?,
        episode: Int?,
        translationId: Int?,
        translationName: String?,
        streamSource: String? = nil,
        currentPosition: Double,
        isPlaying: Bool,
        invitee: SlooshUser,
        swipePartyId: String? = nil
    ) async -> WatchPartySession? {
        guard let user = AuthRepository.shared.currentUser else { return nil }

        let partyId = "wp_\(UUID().uuidString.prefix(10).lowercased())"
        let chatId = MessengerRepository.shared.getOrCreateChatId(peerUserId: invitee.id)
        let playback = WatchPartyPlayback(
            isPlaying: isPlaying,
            positionSec: currentPosition,
            updatedAtMs: calibratedNowMs,
            lastActionByUid: user.id,
            lastActionByName: user.displayName ?? "Хост",
            actionType: isPlaying ? .play : .pause,
            actionTargetTime: currentPosition
        )

        let session = WatchPartySession(
            id: partyId,
            chatId: chatId,
            hostUid: user.id,
            hostName: user.displayName ?? "Хост",
            hostAvatarUrl: user.photoURL,
            guestUid: nil,
            guestName: nil,
            guestAvatarUrl: nil,
            mediaId: mediaId,
            mediaType: mediaType,
            title: title,
            posterUrl: posterUrl,
            season: season,
            episode: episode,
            translationId: translationId,
            translationName: translationName,
            streamSource: streamSource,
            playback: playback,
            status: .active
        )

        // 1. Primary storage: chats/{chatId}/watch_party
        // In live Firebase RTDB rules, chats/{chatId} is guaranteed to allow read/write for both users.
        if let chatPartyUrl = URL(string: "\(databaseBaseURL)/chats/\(chatId)/watch_party.json\(authQueryParam)"),
           let encodedData = try? JSONEncoder().encode(session) {
            var req = URLRequest(url: chatPartyUrl)
            req.httpMethod = "PUT"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = encodedData
            do {
                let (_, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    AppDiagnostics.shared.log("WatchPartyRepository: Failed to write to chat watch party: \(http.statusCode)")
                }
            } catch {
                AppDiagnostics.shared.log("WatchPartyRepository: Error writing to chat watch party: \(DiagnosticLogPrivacy.errorSummary(error))")
            }
        }

        // Mirror to /watch_parties/{partyId} (best-effort background task)
        if let rootUrl = URL(string: "\(databaseBaseURL)/watch_parties/\(partyId).json\(authQueryParam)"),
           let encodedData = try? JSONEncoder().encode(session) {
            Task {
                var req = URLRequest(url: rootUrl)
                req.httpMethod = "PUT"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = encodedData
                _ = try? await URLSession.shared.data(for: req)
            }
        }

        // 2. Send WS room creation immediately + invite into friend's private chat
        self.lastProcessedWsPlaybackSeq = 0
        SlooshRealtimeClient.shared.createWatchPartyRoom(
            session,
            invitedGuestUid: invitee.id,
            swipePartyId: swipePartyId
        )
        _ = await MessengerRepository.shared.sendWatchPartyInvite(toPeerUser: invitee, party: session)

        // 3. Set local state & start listening
        self.activeSession = session
        self.isHost = true
        self.peerUser = invitee
        self.isConnected = true
        self.liveReactions = []
        self.lastProcessedPlaybackUpdatedAtMs = playback.updatedAtMs

        startObservingSession(chatId: chatId, partyId: partyId)
        showToast("Приглашение отправлено \(invitee.displayTitle)")

        return session
    }

    // MARK: - Join Session (Guest)

    public func joinSession(chatId: String? = nil, partyId: String) async -> WatchPartySession? {
        guard let user = AuthRepository.shared.currentUser else { return nil }

        // Candidate URLs: chats/{chatId}/watch_party first, then fallback to watch_parties/{partyId}
        var candidateUrls: [URL] = []
        if let cid = chatId, !cid.isEmpty,
           let url = URL(string: "\(databaseBaseURL)/chats/\(cid)/watch_party.json\(authQueryParam)") {
            candidateUrls.append(url)
        }
        if let rootUrl = URL(string: "\(databaseBaseURL)/watch_parties/\(partyId).json\(authQueryParam)") {
            candidateUrls.append(rootUrl)
        }

        var fetchedSession: WatchPartySession?
        var activeTargetUrl: URL?

        for url in candidateUrls {
            do {
                let (data, resp) = try await URLSession.shared.data(from: url)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { continue }
                if data.isEmpty || String(data: data, encoding: .utf8) == "null" { continue }
                if let decoded = try? JSONDecoder().decode(WatchPartySession.self, from: data), decoded.id == partyId {
                    fetchedSession = decoded
                    activeTargetUrl = url
                    break
                }
            } catch {
                continue
            }
        }

        guard var session = fetchedSession, let targetUrl = activeTargetUrl else {
            showToast("Не удалось подключиться к сессии")
            return nil
        }

        guard session.status == .active else {
            showToast("Совместный просмотр уже завершён")
            return nil
        }

        let resolvedChatId = session.chatId ?? chatId ?? MessengerRepository.shared.getOrCreateChatId(peerUserId: session.hostUid)
        session.chatId = resolvedChatId

        // Update guest info if missing
        if session.guestUid == nil || session.guestUid == user.id {
            session.guestUid = user.id
            session.guestName = user.displayName ?? "Гость"
            session.guestAvatarUrl = user.photoURL

            let patchDict: [String: Any] = [
                "guestUid": user.id,
                "guestName": user.displayName ?? "Гость",
                "guestAvatarUrl": user.photoURL as Any
            ]
            if let patchData = try? JSONSerialization.data(withJSONObject: patchDict) {
                var patchReq = URLRequest(url: targetUrl)
                patchReq.httpMethod = "PATCH"
                patchReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                patchReq.httpBody = patchData
                _ = try? await URLSession.shared.data(for: patchReq)
            }
        }

        // Host becomes peer for guest
        let hostPeer = SlooshUser(
            id: session.hostUid,
            displayName: session.hostName,
            tag: nil,
            avatarUrl: session.hostAvatarUrl
        )

        self.activeSession = session
        self.isHost = false
        self.peerUser = hostPeer
        self.isConnected = true
        self.liveReactions = []
        self.lastProcessedPlaybackUpdatedAtMs = session.playback.updatedAtMs
        self.lastProcessedWsPlaybackSeq = 0
        self.smoothedDrift = 0.0
        self.currentAppliedRate = 1.0
        self.lastDriftEvaluationTime = .distantPast
        self.lastRateChangeTime = .distantPast

        SlooshRealtimeClient.shared.joinWatchPartyRoom(partyId: session.id, displayName: currentUserName)
        startObservingSession(chatId: resolvedChatId, partyId: session.id)
        showToast("Вы подключились к просмотру с \(session.hostName)")

        return session
    }

    /// Fast one-tap join directly from an incoming invite or conversation in chat.
    public func acceptInviteFromChat(partyId: String, chatId: String) {
        guard !isJoiningParty else { return }
        incomingInvite = nil
        isJoiningParty = true
        Task { @MainActor in
            defer { self.isJoiningParty = false }
            if let joined = await joinSession(chatId: chatId, partyId: partyId) {
                if let config = await WatchPartyPlayerResolver.resolveConfig(for: joined) {
                    self.activePartyPlayerConfig = config
                }
            }
        }
    }

    public func acceptInviteFromChat(chatId: String) async {
        guard !isJoiningParty else { return }
        await MainActor.run {
            self.isJoiningParty = true
        }
        defer {
            Task { @MainActor in
                self.isJoiningParty = false
            }
        }
        guard let url = URL(string: "\(databaseBaseURL)/chats/\(chatId)/watch_party.json\(authQueryParam)") else { return }
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return }
            guard let session = try? JSONDecoder().decode(WatchPartySession.self, from: data), session.status == .active else { return }

            if let joined = await joinSession(chatId: chatId, partyId: session.id) {
                if let config = await WatchPartyPlayerResolver.resolveConfig(for: joined) {
                    await MainActor.run {
                        self.activePartyPlayerConfig = config
                    }
                }
            }
        } catch {
            AppDiagnostics.shared.log("WatchPartyRepository: Failed to accept invite from chat: \(DiagnosticLogPrivacy.errorSummary(error))")
        }
    }

    // MARK: - Leave Session

    public func leaveSession(reason: WatchPartyActionType = .leave) {
        guard let session = activeSession else { return }
        let actor = currentUserId
        let closeParty = WatchPartyClosePolicy.canClose(session: session, localIsHost: isHost, actor: actor)
        let intent = WatchPartyCloseIntent(
            partyId: session.id, hostUid: actor, hostName: currentUserName,
            reason: reason, timestampMs: calibratedNowMs
        )
        finishLocalSession(partyId: session.id, closeParty: closeParty)

        // WS already has host-only close semantics. Guest leave must not write
        // a contradictory closed state into Firebase fallback mirrors.
        if closeParty {
            Task { await self.closeFirebaseRoom(intent, chatId: session.chatId) }
        }
    }

    private func closeFirebaseRoom(_ intent: WatchPartyCloseIntent, chatId: String?) async {
        func stillCurrent() -> Bool {
            AuthRepository.shared.currentUser?.id == intent.hostUid && activeSession?.id != intent.partyId
        }
        guard stillCurrent(), WatchPartyClosePolicy.validKey(intent.partyId) else { return }
        _ = await AuthRepository.shared.ensureFreshToken()
        guard stillCurrent(),
              let token = AuthRepository.shared.currentUser?.idToken, !token.isEmpty else { return }

        var paths = ["watch_parties/\(intent.partyId).json"]
        if let chatId, WatchPartyClosePolicy.validKey(chatId) {
            paths.append("chats/\(chatId)/watch_party.json")
        }
        for path in paths {
            guard stillCurrent() else { return }
            guard var components = URLComponents(string: "\(databaseBaseURL)/\(path)") else { continue }
            components.queryItems = [URLQueryItem(name: "auth", value: token)]
            guard let url = components.url else { continue }
            do {
                try await WatchPartyClosePolicy.close(url: url, intent: intent, stillCurrent: stillCurrent) { request in
                    let (data, response) = try await URLSession.shared.data(for: request)
                    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                    return (data, http)
                }
            } catch {
                guard stillCurrent() else { return }
                AppDiagnostics.shared.log("WatchParty: fallback close not confirmed")
            }
        }
    }

    private func finishLocalSession(partyId: String, closeParty: Bool) {
        guard activeSession?.id == partyId else { return }
        observationGeneration = nil
        realtimeStreamTask?.cancel()
        realtimeStreamTask = nil
        pollingTask?.cancel()
        pollingTask = nil
        scheduledPlayTask?.cancel()
        scheduledPlayTask = nil
        smoothedDrift = 0.0
        currentAppliedRate = 1.0

        SlooshRealtimeClient.shared.leaveWatchPartyRoom(partyId: partyId, closeParty: closeParty)
        self.liveReactions = []
        self.activeSession = nil
        self.peerUser = nil
        self.isHost = false
        self.isConnected = false
        self.peerClockOffsetMs = 0
        self.smoothedDrift = 0.0
        self.lastProcessedPlaybackUpdatedAtMs = 0
        self.lastProcessedWsPlaybackSeq = 0
        self.lastDriftEvaluationTime = .distantPast
        self.lastRateChangeTime = .distantPast
        onSessionEnded?()
    }

    // MARK: - Send Playback Action

    public func sendPlaybackAction(
        isPlaying: Bool,
        positionSec: Double,
        action: WatchPartyActionType,
        targetTime: Double? = nil,
        scheduledStartMs: Int64? = nil
    ) {
        guard let session = activeSession, isConnected else { return }
        guard !isApplyingRemoteAction else { return }

        let partyId = session.id
        let chatId = session.chatId
        let myId = currentUserId
        let myName = currentUserName
        let nowMs = calibratedNowMs

        if action == .pause {
            scheduledPlayTask?.cancel()
            scheduledPlayTask = nil
        }

        let effectiveStartMs: Int64? = {
            if isPlaying && (action == .play || action == .seek) {
                return scheduledStartMs ?? (nowMs + 250)
            }
            return nil
        }()

        AppDiagnostics.shared.log("[WatchParty] sendPlaybackAction: action=\(action.rawValue), isPlaying=\(isPlaying), pos=\(positionSec), scheduledStartMs=\(String(describing: effectiveStartMs))")

        let activeSpeed = session.playback.speed > 0 ? session.playback.speed : 1.0

        var playbackDict: [String: Any] = [
            "isPlaying": isPlaying,
            "positionSec": positionSec,
            "updatedAtMs": effectiveStartMs ?? nowMs,
            "lastActionByUid": myId,
            "lastActionByName": myName,
            "actionType": action.rawValue,
            "actionTargetTime": targetTime ?? positionSec,
            "speed": activeSpeed
        ]
        if let effectiveStartMs {
            playbackDict["scheduledStartMs"] = effectiveStartMs
        }

        // Optimistically update local activeSession model
        self.activeSession?.playback = WatchPartyPlayback(
            isPlaying: isPlaying,
            positionSec: positionSec,
            updatedAtMs: effectiveStartMs ?? nowMs,
            lastActionByUid: myId,
            lastActionByName: myName,
            actionType: action,
            actionTargetTime: targetTime ?? positionSec,
            scheduledStartMs: effectiveStartMs,
            speed: activeSpeed
        )
        self.lastProcessedPlaybackUpdatedAtMs = effectiveStartMs ?? nowMs

        let wsAction: String = {
            switch action {
            case .pause: return "pause"
            case .seek: return "seek"
            case .changeSpeed: return "rate"
            case .changeEpisode: return "episode"
            case .changeVoiceover: return "voiceover"
            case .switchMedia: return "switch_media"
            default: return "play"
            }
        }()
        SlooshRealtimeClient.shared.syncWatchPartyRoom(
            partyId: partyId,
            actionType: wsAction,
            isPlaying: isPlaying,
            positionSec: positionSec,
            playbackRate: activeSpeed,
            scheduledStartMs: effectiveStartMs,
            actorName: myName
        )

        Task {
            let playbackData = try? JSONSerialization.data(withJSONObject: playbackDict)

            if let cid = chatId,
               let url = URL(string: "\(databaseBaseURL)/chats/\(cid)/watch_party/playback.json\(authQueryParam)") {
                var req = URLRequest(url: url)
                req.httpMethod = "PATCH"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = playbackData
                if let (_, resp) = try? await URLSession.shared.data(for: req) {
                    syncServerTime(from: resp)
                }
            }

            if let rootUrl = URL(string: "\(databaseBaseURL)/watch_parties/\(partyId)/playback.json\(authQueryParam)") {
                var req = URLRequest(url: rootUrl)
                req.httpMethod = "PATCH"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = playbackData
                if let (_, resp) = try? await URLSession.shared.data(for: req) {
                    syncServerTime(from: resp)
                }
            }
        }
    }

    // MARK: - Send Speed Change

    public func sendSpeedChange(speed: Float) {
        guard let session = activeSession, isConnected else { return }
        guard !isApplyingRemoteAction else { return }

        let partyId = session.id
        let chatId = session.chatId
        let myId = currentUserId
        let myName = currentUserName
        let nowMs = calibratedNowMs
        let currentPos = localPlaybackTimeProvider?() ?? session.playback.positionSec

        AppDiagnostics.shared.log("[WatchParty] sendSpeedChange: speed=\(speed)x, pos=\(currentPos)")

        var newPlayback = session.playback
        newPlayback.speed = speed
        newPlayback.positionSec = currentPos
        newPlayback.updatedAtMs = nowMs
        newPlayback.lastActionByUid = myId
        newPlayback.lastActionByName = myName
        newPlayback.actionType = .changeSpeed
        newPlayback.actionTargetTime = currentPos

        self.activeSession?.playback = newPlayback
        self.lastProcessedPlaybackUpdatedAtMs = nowMs
        self.currentAppliedRate = speed

        SlooshRealtimeClient.shared.syncWatchPartyRoom(
            partyId: partyId,
            actionType: "rate",
            isPlaying: newPlayback.isPlaying,
            positionSec: currentPos,
            playbackRate: speed,
            actorName: myName
        )

        let playbackDict: [String: Any] = [
            "isPlaying": newPlayback.isPlaying,
            "positionSec": currentPos,
            "updatedAtMs": nowMs,
            "lastActionByUid": myId,
            "lastActionByName": myName,
            "actionType": WatchPartyActionType.changeSpeed.rawValue,
            "actionTargetTime": currentPos,
            "speed": speed
        ]

        Task {
            let playbackData = try? JSONSerialization.data(withJSONObject: playbackDict)

            if let cid = chatId,
               let url = URL(string: "\(databaseBaseURL)/chats/\(cid)/watch_party/playback.json\(authQueryParam)") {
                var req = URLRequest(url: url)
                req.httpMethod = "PATCH"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = playbackData
                if let (_, resp) = try? await URLSession.shared.data(for: req) {
                    syncServerTime(from: resp)
                }
            }

            if let rootUrl = URL(string: "\(databaseBaseURL)/watch_parties/\(partyId)/playback.json\(authQueryParam)") {
                var req = URLRequest(url: rootUrl)
                req.httpMethod = "PATCH"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = playbackData
                if let (_, resp) = try? await URLSession.shared.data(for: req) {
                    syncServerTime(from: resp)
                }
            }
        }
    }

    // MARK: - Send Episode Change

    public func sendEpisodeChange(season: Int, episode: Int) {
        guard let session = activeSession, isConnected else { return }
        guard !isApplyingRemoteAction else { return }

        let partyId = session.id
        let chatId = session.chatId
        let myId = currentUserId
        let myName = currentUserName
        let nowMs = calibratedNowMs
        let currentSpeed = session.playback.speed > 0 ? session.playback.speed : 1.0

        AppDiagnostics.shared.log("[WatchParty] sendEpisodeChange: S\(season)E\(episode)")

        let playbackDict: [String: Any] = [
            "isPlaying": true,
            "positionSec": 0.0,
            "updatedAtMs": nowMs,
            "lastActionByUid": myId,
            "lastActionByName": myName,
            "actionType": WatchPartyActionType.changeEpisode.rawValue,
            "actionTargetTime": 0.0,
            "speed": currentSpeed
        ]

        let patchDict: [String: Any] = [
            "season": season,
            "episode": episode,
            "updatedAtMs": nowMs,
            "playback": playbackDict
        ]

        self.activeSession?.season = season
        self.activeSession?.episode = episode
        self.activeSession?.playback = WatchPartyPlayback(
            isPlaying: true,
            positionSec: 0.0,
            updatedAtMs: nowMs,
            lastActionByUid: myId,
            lastActionByName: myName,
            actionType: .changeEpisode,
            actionTargetTime: 0.0,
            speed: currentSpeed
        )
        self.lastProcessedPlaybackUpdatedAtMs = nowMs
        self.smoothedDrift = 0.0

        SlooshRealtimeClient.shared.syncWatchPartyRoom(
            partyId: partyId,
            actionType: "episode",
            isPlaying: true,
            positionSec: 0.0,
            playbackRate: currentSpeed,
            season: season,
            episode: episode,
            actorName: myName
        )

        Task {
            let patchData = try? JSONSerialization.data(withJSONObject: patchDict)

            if let cid = chatId,
               let url = URL(string: "\(databaseBaseURL)/chats/\(cid)/watch_party.json\(authQueryParam)") {
                var req = URLRequest(url: url)
                req.httpMethod = "PATCH"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = patchData
                if let (_, resp) = try? await URLSession.shared.data(for: req) {
                    syncServerTime(from: resp)
                }
            }

            if let rootUrl = URL(string: "\(databaseBaseURL)/watch_parties/\(partyId).json\(authQueryParam)") {
                var req = URLRequest(url: rootUrl)
                req.httpMethod = "PATCH"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = patchData
                if let (_, resp) = try? await URLSession.shared.data(for: req) {
                    syncServerTime(from: resp)
                }
            }
        }
    }

    // MARK: - Send Voiceover Change

    public func sendVoiceoverChange(translationName: String) {
        guard let session = activeSession, isConnected else { return }
        guard !isApplyingRemoteAction else { return }

        let partyId = session.id
        let chatId = session.chatId
        let nowMs = calibratedNowMs
        let myId = currentUserId
        let myName = currentUserName

        AppDiagnostics.shared.log("[WatchParty] sendVoiceoverChange: translationName=\(translationName)")
        self.activeSession?.translationName = translationName

        SlooshRealtimeClient.shared.syncWatchPartyRoom(
            partyId: partyId,
            actionType: "voiceover",
            isPlaying: session.playback.isPlaying,
            positionSec: session.playback.positionSec,
            playbackRate: session.playback.speed,
            translationName: translationName,
            actorName: myName
        )

        Task {
            let playbackDict: [String: Any] = [
                "isPlaying": session.playback.isPlaying,
                "positionSec": session.playback.positionSec,
                "updatedAtMs": nowMs,
                "lastActionByUid": myId,
                "lastActionByName": myName,
                "actionType": session.playback.actionType.rawValue,
                "actionTargetTime": session.playback.actionTargetTime ?? session.playback.positionSec,
                "speed": session.playback.speed
            ]
            let patchDict: [String: Any] = [
                "translationName": translationName,
                "updatedAtMs": nowMs,
                "playback": playbackDict
            ]
            let patchData = try? JSONSerialization.data(withJSONObject: patchDict)

            if let cid = chatId,
               let url = URL(string: "\(databaseBaseURL)/chats/\(cid)/watch_party.json\(authQueryParam)") {
                var req = URLRequest(url: url)
                req.httpMethod = "PATCH"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = patchData
                if let (_, resp) = try? await URLSession.shared.data(for: req) {
                    syncServerTime(from: resp)
                }
            }

            if let rootUrl = URL(string: "\(databaseBaseURL)/watch_parties/\(partyId).json\(authQueryParam)") {
                var req = URLRequest(url: rootUrl)
                req.httpMethod = "PATCH"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = patchData
                if let (_, resp) = try? await URLSession.shared.data(for: req) {
                    syncServerTime(from: resp)
                }
            }
        }
    }

    // MARK: - Polling & Real-time Observation

    private func startObservingSession(chatId: String, partyId: String) {
        realtimeStreamTask?.cancel()
        pollingTask?.cancel()
        let generation = UUID()
        observationGeneration = generation

        // 1. Firebase SSE fallback stream (stays quiet while primary WebSocket is healthy)
        realtimeStreamTask = Task { [weak self] in
            var forceTokenRefreshNext = false
            while !Task.isCancelled {
                guard let self else { break }
                if SlooshRealtimeClient.shared.isConnected {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    continue
                }
                let query = await self.freshAuthQueryParam(force: forceTokenRefreshNext)
                forceTokenRefreshNext = false
                if Task.isCancelled { break }
                let urlString = "\(self.databaseBaseURL)/chats/\(chatId)/watch_party.json\(query)"
                guard let streamUrl = URL(string: urlString) else { break }

                var req = URLRequest(url: streamUrl)
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                req.timeoutInterval = 300

                do {
                    let (asyncBytes, response) = try await URLSession.shared.bytes(for: req)
                    self.syncServerTime(from: response)
                    if let http = response as? HTTPURLResponse, http.statusCode == 401 || http.statusCode == 403 {
                        forceTokenRefreshNext = true
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        continue
                    }

                    var currentEvent = ""
                    for try await line in asyncBytes.lines {
                        if Task.isCancelled { break }
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.hasPrefix("event: ") {
                            currentEvent = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                        } else if trimmed.hasPrefix("data: ") {
                            let dataStr = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                            if currentEvent == "put" || currentEvent == "patch" {
                                await self.handleStreamPayload(dataStr, chatId: chatId, partyId: partyId, generation: generation)
                            }
                        }
                    }
                } catch {
                    // SSE connection reset or network switch
                }

                if Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }

        // 2. Fallback reconciliation loop (15s while WebSocket is active, 3s when WS is offline)
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                let sleepSec: UInt64 = SlooshRealtimeClient.shared.isConnected ? 15 : 3
                try? await Task.sleep(nanoseconds: sleepSec * 1_000_000_000)
                if Task.isCancelled { break }
                if !SlooshRealtimeClient.shared.isConnected {
                    await self?.pollSessionState(chatId: chatId, partyId: partyId, generation: generation)
                }
            }
        }
    }

    private func isCurrentObservation(partyId: String, generation: UUID) -> Bool {
        observationGeneration == generation && activeSession?.id == partyId
    }

    private func handleStreamPayload(_ jsonString: String, chatId: String, partyId: String, generation: UUID) async {
        guard isCurrentObservation(partyId: partyId, generation: generation),
              let data = jsonString.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = json["path"] as? String else { return }
        if path == "/", let dict = json["data"] as? [String: Any],
           let encoded = try? JSONSerialization.data(withJSONObject: dict),
           let remote = try? JSONDecoder().decode(WatchPartySession.self, from: encoded) {
            guard remote.id == partyId else { return }
            processRemoteSessionUpdate(remote)
            return
        }
        // The stream is on the mutable chat alias. A partial event or null carries
        // no room identity: reconcile a tagged snapshot rather than applying it to the active room.
        await pollSessionState(chatId: chatId, partyId: partyId, generation: generation,
                               confirmRemoval: path == "/" && json["data"] is NSNull)
    }

    private func pollSessionState(chatId: String, partyId: String, generation: UUID, confirmRemoval: Bool = false) async {
        guard isCurrentObservation(partyId: partyId, generation: generation) else { return }
        let query = await freshAuthQueryParam()
        let paths = ["chats/\(chatId)/watch_party", "watch_parties/\(partyId)"]
        var confirmedMissing = 0
        for path in paths {
            guard isCurrentObservation(partyId: partyId, generation: generation),
                  let url = URL(string: "\(databaseBaseURL)/\(path).json\(query)") else { return }
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  let http = response as? HTTPURLResponse else { continue }
            guard isCurrentObservation(partyId: partyId, generation: generation) else { return }
            syncServerTime(from: http)
            if http.statusCode == 401 {
                _ = await AuthRepository.shared.ensureFreshToken(force: true)
                return
            }
            guard (200...299).contains(http.statusCode) else { continue }
            if String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == "null" {
                confirmedMissing += 1
                continue
            }
            guard let remote = try? JSONDecoder().decode(WatchPartySession.self, from: data),
                  remote.id == partyId else { continue }
            processRemoteSessionUpdate(remote)
            return
        }
        // The observed room was removed, not a local user's request to leave. Never
        // write a close event to a chat alias which could now point at a different room.
        if confirmRemoval, confirmedMissing == paths.count,
           isCurrentObservation(partyId: partyId, generation: generation), var ended = activeSession {
            ended.status = .closed
            processRemoteSessionUpdate(ended)
        }
    }

    private func processRemoteSessionUpdate(_ remote: WatchPartySession, wsSeq: Int? = nil) {
        guard activeSession?.id == remote.id else { return }
        // 1. Check if session was terminated
        if remote.status == .closed {
            let friendName = peerUser?.displayTitle ?? "Друг"
            showToast("\(friendName) вышел из совместного просмотра")
            AppDiagnostics.shared.log("[WatchParty] Remote session closed")
            finishLocalSession(partyId: remote.id, closeParty: false)
            return
        }

        // 2. Notify host when guest connects
        if isHost && activeSession?.guestUid == nil, let gUid = remote.guestUid, !gUid.isEmpty {
            let gName = remote.guestName ?? peerUser?.displayTitle ?? "Друг"
            showToast("\(gName) подключился к просмотру")
            AppDiagnostics.shared.log("[WatchParty] Guest connected: \(gName) (\(gUid))")
            self.activeSession?.guestUid = gUid
            self.activeSession?.guestName = gName
            self.activeSession?.guestAvatarUrl = remote.guestAvatarUrl
        }

        // 3. Ignore actions originated by current user
        let action = remote.playback

        // Peer Clock Calibration:
        // When WS NTP clock calibration is active, serverNowMs is authoritative and peerClockOffsetMs stays 0.
        // In HTTP fallback mode, the guest continuously phase-locks its clock to the host.
        let rt = SlooshRealtimeClient.shared
        if rt.isConnected && rt.hasCalibratedClock {
            peerClockOffsetMs = 0
        } else if !isHost && action.lastActionByUid != currentUserId && action.updatedAtMs > 0 {
            let localNow = Int64(Date().timeIntervalSince1970 * 1000)
            let estimatedTransitMs: Int64 = 45
            let sampleOffset = (action.updatedAtMs + estimatedTransitMs) - localNow
            if abs(sampleOffset) < 15_000 {
                if peerClockOffsetMs == 0 {
                    peerClockOffsetMs = sampleOffset
                } else {
                    peerClockOffsetMs = (peerClockOffsetMs * 7 + sampleOffset * 3) / 10
                }
                AppDiagnostics.shared.log("[WatchParty] Peer clock calibrated: offset=\(peerClockOffsetMs)ms (sample=\(sampleOffset)ms)")
            }
        }

        if action.lastActionByUid == currentUserId {
            self.activeSession = remote
            return
        }

        isApplyingRemoteAction = true
        defer { isApplyingRemoteAction = false }

        // 4. Check for episode changes in serials
        if let newSeason = remote.season, let newEpisode = remote.episode {
            let seasonChanged = (activeSession?.season == nil || newSeason != activeSession?.season)
            let episodeChanged = (activeSession?.episode == nil || newEpisode != activeSession?.episode)
            if seasonChanged || episodeChanged {
                activeSession?.season = newSeason
                activeSession?.episode = newEpisode
                lastProcessedPlaybackUpdatedAtMs = max(lastProcessedPlaybackUpdatedAtMs, action.updatedAtMs)
                showToast("\(action.lastActionByName) переключил(а) на \(newEpisode) серию")
                AppDiagnostics.shared.log("[WatchParty] Remote episode changed to S\(newSeason)E\(newEpisode)")
                onRemoteEpisodeChange?(newSeason, newEpisode)
                return
            }
        }

        // 5. Check for voiceover changes
        if let newVoice = remote.translationName, !newVoice.isEmpty {
            let oldVoice = activeSession?.translationName
            if let oldVoice, oldVoice != newVoice {
                activeSession?.translationName = newVoice
                showToast("Озвучка изменена на: \(newVoice)")
                AppDiagnostics.shared.log("[WatchParty] Remote voiceover changed to \(newVoice)")
                onRemoteVoiceoverChange?(newVoice)
            } else if oldVoice == nil {
                activeSession?.translationName = newVoice
            }
        }

        // 5b. Check for playback speed changes
        let remoteSpeed = action.speed > 0 ? action.speed : 1.0
        let currentSpeed = activeSession?.playback.speed ?? 1.0
        if action.actionType == .changeSpeed || abs(remoteSpeed - currentSpeed) > 0.01 {
            activeSession?.playback.speed = remoteSpeed
            currentAppliedRate = remoteSpeed
            let speedText = (remoteSpeed == floor(remoteSpeed)) ? String(format: "%.1fx", remoteSpeed) : String(format: "%.2gx", remoteSpeed)
            showToast("\(action.lastActionByName) установил(а) скорость: \(speedText)")
            AppDiagnostics.shared.log("[WatchParty] Remote speed changed to \(remoteSpeed)x")
            onRemoteSpeedChange?(remoteSpeed)
        }

        // 6. Check if this playback action was ALREADY processed!
        // Prevents endless re-triggering of seek/play on every polling tick while preserving distinct WS seq events.
        let isNewerWsSeq = (wsSeq ?? 0) > 0
        guard isNewerWsSeq || action.updatedAtMs > lastProcessedPlaybackUpdatedAtMs else {
            self.activeSession = remote
            return
        }
        lastProcessedPlaybackUpdatedAtMs = max(lastProcessedPlaybackUpdatedAtMs, action.updatedAtMs)

        // 7. Handle Play / Pause / Seek events with buffer protection
        let nowMs = calibratedNowMs
        let targetPos = action.targetPosition(at: nowMs)
        let localTime = localPlaybackTimeProvider?() ?? 0

        AppDiagnostics.shared.log("[WatchParty] processRemoteAction: type=\(action.actionType.rawValue), isPlaying=\(action.isPlaying), remotePos=\(action.positionSec), targetPos=\(targetPos), localTime=\(localTime)")

        if action.actionType == .pause && action.isPlaying == false {
            scheduledPlayTask?.cancel()
            scheduledPlayTask = nil
            showToast("\(action.lastActionByName) поставил(а) на паузу")
            onRemotePause?()
            // Always align to the exact paused frame if difference is noticeable (> 0.05s)
            if abs(localTime - action.positionSec) > 0.05 {
                AppDiagnostics.shared.log("[WatchParty] Aligning pause position from \(localTime) to \(action.positionSec)")
                onRemoteSeek?(action.positionSec)
            }
        } else if action.actionType == .play && action.isPlaying == true {
            showToast("\(action.lastActionByName) возобновил(а) просмотр")
            // Only seek on play resume if there is a massive jump (> 0.5s) to avoid unnecessary buffer stalls.
            // For normal sub-second differences, the continuous P-controller seamlessly phase-locks without interruptions.
            if abs(localTime - targetPos) > 0.50 {
                AppDiagnostics.shared.log("[WatchParty] Aligning play position from \(localTime) to \(targetPos)")
                onRemoteSeek?(targetPos)
            }
            if let scheduledStart = action.scheduledStartMs {
                let delayMs = max(0, scheduledStart - nowMs)
                let expectedSessionId = remote.id
                scheduledPlayTask?.cancel()
                scheduledPlayTask = Task { @MainActor [weak self] in
                    if delayMs > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                    }
                    guard let self, !Task.isCancelled, self.activeSession?.id == expectedSessionId else { return }
                    self.isApplyingRemoteAction = true
                    defer { self.isApplyingRemoteAction = false }
                    self.onRemotePlay?()
                }
            } else {
                scheduledPlayTask?.cancel()
                scheduledPlayTask = nil
                onRemotePlay?()
            }
        } else if action.actionType == .seek {
            let timeStr = formatSecondsToTime(targetPos)
            showToast("\(action.lastActionByName) перемотал(а) на \(timeStr)")
            // Explicit seek: jump to target and match play/pause state
            onRemoteSeek?(targetPos)
            if action.isPlaying {
                if let scheduledStart = action.scheduledStartMs {
                    let delayMs = max(0, scheduledStart - nowMs)
                    let expectedSessionId = remote.id
                    scheduledPlayTask?.cancel()
                    scheduledPlayTask = Task { @MainActor [weak self] in
                        if delayMs > 0 {
                            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                        }
                        guard let self, !Task.isCancelled, self.activeSession?.id == expectedSessionId else { return }
                        self.isApplyingRemoteAction = true
                        defer { self.isApplyingRemoteAction = false }
                        self.onRemotePlay?()
                    }
                } else {
                    scheduledPlayTask?.cancel()
                    scheduledPlayTask = nil
                    onRemotePlay?()
                }
            } else {
                scheduledPlayTask?.cancel()
                scheduledPlayTask = nil
                onRemotePause?()
            }
        }

        self.activeSession = remote
    }

    /// Evaluates clock drift and returns recommended playback rate or seek target.
    /// Safely throttled to avoid endless seek loops while buffering.
    public func evaluateDrift(
        localCurrentTime: Double,
        duration: Double = 0,
        localIsPlaying: Bool,
        isBuffering: Bool = false,
        isUserSeeking: Bool = false,
        localSeason: Int? = nil,
        localEpisode: Int? = nil
    ) {
        guard let session = activeSession, isConnected else { return }
        guard !isApplyingRemoteAction else { return }
        guard !isBuffering && !isUserSeeking else { return }

        // If local episode differs from session episode, pause drift evaluation
        if let remSeason = session.season, let remEpisode = session.episode {
            if let locSeason = localSeason, let locEpisode = localEpisode {
                if remSeason != locSeason || remEpisode != locEpisode {
                    return
                }
            }
        }

        // Throttle drift checks to at most once every 0.35 seconds for rapid phase-lock
        let now = Date()
        guard now.timeIntervalSince(lastDriftEvaluationTime) >= 0.35 else { return }
        lastDriftEvaluationTime = now

        let playback = session.playback
        let baseSpeed = playback.speed > 0 ? playback.speed : 1.0

        // If remote is paused, ensure local is paused
        if !playback.isPlaying && localIsPlaying {
            onRemotePause?()
            return
        }

        // Only calibrate drift when BOTH are actively playing
        guard playback.isPlaying && localIsPlaying else {
            if currentAppliedRate != baseSpeed {
                currentAppliedRate = baseSpeed
                onRemoteRateChange?(baseSpeed)
            }
            return
        }

        let nowMs = calibratedNowMs
        var targetPos = playback.targetPosition(at: nowMs)

        // Clamp target position to duration if known to avoid seeking past end of video
        if duration > 10.0 {
            if targetPos >= duration - 2.0 {
                return
            }
            targetPos = min(targetPos, duration - 2.0)
        }

        let instantaneousDrift = localCurrentTime - targetPos // positive = local ahead, negative = local behind

        // Exponential Moving Average to smooth out timer and packet jitter
        if smoothedDrift == 0.0 {
            smoothedDrift = instantaneousDrift
        } else {
            smoothedDrift = (smoothedDrift * 0.70) + (instantaneousDrift * 0.30)
        }
        let absDrift = abs(smoothedDrift)

        // Sub-frame proportional rate controller:
        var desiredRate: Float = baseSpeed

        if absDrift <= 0.025 {
            // Tier 1: Sub-frame lockstep (<= 25ms = less than one video frame). Perfectly in phase!
            desiredRate = baseSpeed
        } else if absDrift <= 0.150 {
            // Tier 2: Micro-slew (25ms - 150ms).
            // Proportional controller: e = smoothedDrift (positive = local ahead).
            // Rate adjustment = -P * e.
            // Clamped to at most +/- 3.5% rate change (completely inaudible, closes gap in 1.5 - 2s).
            let pGain: Float = 0.25
            let delta = Float(-smoothedDrift) * pGain
            let clampedDelta = max(-0.035, min(0.035, delta))
            desiredRate = baseSpeed * (1.0 + clampedDelta)
        } else if absDrift <= 0.600 {
            // Tier 3: Catch-up zone (150ms - 600ms).
            // Smooth +/- 5.5% rate slew to close gap quickly without buffering or freezing.
            let adjustment: Float = 0.055
            desiredRate = smoothedDrift < 0 ? (baseSpeed * (1.0 + adjustment)) : (baseSpeed * (1.0 - adjustment))
        } else if absDrift <= 1.80 {
            // Tier 4: Fast slew zone (600ms - 1.8s).
            // +/- 10% rate adjustment.
            let adjustment: Float = 0.10
            desiredRate = smoothedDrift < 0 ? (baseSpeed * (1.0 + adjustment)) : (baseSpeed * (1.0 - adjustment))
        } else {
            // Tier 5: Frame-accurate seek (> 1.8s, e.g. after long stall or app backgrounding).
            AppDiagnostics.shared.log("[WatchParty] Drift > 1.8s (\(String(format: "%.2f", absDrift))s), resyncing seek to \(targetPos)")
            smoothedDrift = 0.0
            currentAppliedRate = baseSpeed
            onRemoteSeek?(targetPos)
            return
        }

        // Apply rate if changed by >= 0.2% or snapped back to baseSpeed
        if abs(desiredRate - currentAppliedRate) >= 0.002 || (desiredRate == baseSpeed && currentAppliedRate != baseSpeed) {
            let elapsedSinceRateChange = now.timeIntervalSince(lastRateChangeTime)
            if desiredRate == baseSpeed || elapsedSinceRateChange >= 0.35 {
                lastRateChangeTime = now
                currentAppliedRate = desiredRate
                AppDiagnostics.shared.log("[WatchParty] Precision P-controller slew: drift=\(String(format: "%.3f", smoothedDrift))s, rate=\(desiredRate)x, base=\(baseSpeed)x")
                onRemoteRateChange?(desiredRate)
            }
        }
    }

    private func formatSecondsToTime(_ totalSec: Double) -> String {
        let sec = Int(max(0, totalSec))
        let h = sec / 3600
        let m = (sec % 3600) / 60
        let s = sec % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        } else {
            return String(format: "%d:%02d", m, s)
        }
    }
}
