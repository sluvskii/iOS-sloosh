import Foundation
import CoreGraphics

// MARK: - Swipe-to-Reply Gesture Policy

public enum MessengerSwipeReplyPolicy {
    public static let activationMinHorizontal: CGFloat = 12
    public static let horizontalDominanceRatio: CGFloat = 1.35
    public static let triggerDistance: CGFloat = 52
    public static let maxVisualOffset: CGFloat = 76

    /// Determines whether a drag vector should lock onto horizontal swipe-to-reply.
    /// Strictly right-to-left (`dx < 0`) so left-to-right interactive swipe-back never conflicts.
    public static func shouldLockHorizontal(translation: CGSize) -> Bool {
        guard translation.width < -activationMinHorizontal else { return false }
        let absX = abs(translation.width)
        let absY = abs(translation.height)
        return absX > absY * horizontalDominanceRatio
    }

    /// Determines whether a drag vector is clearly vertical scrolling.
    public static func shouldLockVertical(translation: CGSize) -> Bool {
        let absX = abs(translation.width)
        let absY = abs(translation.height)
        return absY > 10 && absY >= absX
    }

    /// Smooth right-to-left rubber-band translation (always <= 0).
    /// Tracks 1:1 up to `triggerDistance`, then applies asymptotic resistance toward `maxVisualOffset`.
    public static func rubberBandOffset(rawTranslationX: CGFloat) -> CGFloat {
        guard rawTranslationX < 0 else { return 0 }
        let distance = -rawTranslationX
        if distance <= triggerDistance {
            return -distance
        }
        let excess = distance - triggerDistance
        let capSpan = max(1, maxVisualOffset - triggerDistance)
        let damped = capSpan * (1.0 - exp(-excess / (capSpan * 1.85)))
        return -(triggerDistance + damped)
    }

    /// Normalized 0...1 visual progress for the trailing reply badge.
    public static func badgeProgress(offsetX: CGFloat) -> CGFloat {
        let magnitude = max(0, -offsetX)
        return min(1, max(0, (magnitude - 8) / max(1, triggerDistance - 8)))
    }

    /// Returns true when release should trigger replying to the swiped message.
    public static func shouldTriggerReply(offsetX: CGFloat, predictedTranslationX: CGFloat) -> Bool {
        let magnitude = -offsetX
        if magnitude >= triggerDistance {
            return true
        }
        return magnitude >= 26 && predictedTranslationX <= -(triggerDistance * 1.4)
    }
}

// MARK: - Long-Press Context Menu Placement Layout

public struct MessageContextMenuPlacement: Equatable, Sendable {
    public let reactionBarOriginY: CGFloat
    public let bubbleOriginY: CGFloat
    public let bubbleHeight: CGFloat
    public let actionMenuOriginY: CGFloat
    public let isBubbleClippedToMaxHeight: Bool

    public init(
        reactionBarOriginY: CGFloat,
        bubbleOriginY: CGFloat,
        bubbleHeight: CGFloat,
        actionMenuOriginY: CGFloat,
        isBubbleClippedToMaxHeight: Bool
    ) {
        self.reactionBarOriginY = reactionBarOriginY
        self.bubbleOriginY = bubbleOriginY
        self.bubbleHeight = bubbleHeight
        self.actionMenuOriginY = actionMenuOriginY
        self.isBubbleClippedToMaxHeight = isBubbleClippedToMaxHeight
    }
}

public enum MessageContextMenuLayout {
    public static let reactionBarHeight: CGFloat = 52
    public static let verticalSpacing: CGFloat = 10
    public static let edgePadding: CGFloat = 14
    public static let actionRowHeight: CGFloat = 46

    public static func estimatedActionMenuHeight(actionCount: Int) -> CGFloat {
        CGFloat(max(1, actionCount)) * actionRowHeight + 8
    }

    /// Computes vertical origins for [Reaction Bar] + [Focused Bubble] + [Action Menu]
    /// so all three remain completely inside the safe viewport while staying close to the original bubble.
    public static func resolve(
        sourceFrame: CGRect,
        containerHeight: CGFloat,
        safeTop: CGFloat,
        safeBottom: CGFloat,
        actionCount: Int,
        reactionBarHeight: CGFloat = reactionBarHeight,
        spacing: CGFloat = verticalSpacing
    ) -> MessageContextMenuPlacement {
        let menuHeight = estimatedActionMenuHeight(actionCount: actionCount)
        let topLimit = safeTop + edgePadding
        let bottomLimit = max(topLimit + 120, containerHeight - safeBottom - edgePadding)
        let availableHeight = max(120, bottomLimit - topLimit)

        let chromeHeight = reactionBarHeight + menuHeight + spacing * 2
        let maxBubbleHeight = max(84, availableHeight - chromeHeight)
        let rawBubbleHeight = max(38, sourceFrame.height)
        let fittedBubbleHeight = min(rawBubbleHeight, maxBubbleHeight)
        let isClipped = rawBubbleHeight > maxBubbleHeight + 0.5

        let minBubbleY = topLimit + reactionBarHeight + spacing
        let maxBubbleY = max(minBubbleY, bottomLimit - menuHeight - spacing - fittedBubbleHeight)

        let preferredBubbleY = sourceFrame.minY
        let clampedBubbleY = min(max(preferredBubbleY, minBubbleY), maxBubbleY)

        return MessageContextMenuPlacement(
            reactionBarOriginY: clampedBubbleY - spacing - reactionBarHeight,
            bubbleOriginY: clampedBubbleY,
            bubbleHeight: fittedBubbleHeight,
            actionMenuOriginY: clampedBubbleY + fittedBubbleHeight + spacing,
            isBubbleClippedToMaxHeight: isClipped
        )
    }
}

// MARK: - Quick Reactions & Race-Free Merge Policy

public enum MessengerReactionPolicy {
    public static let quickEmojis: [String] = ["❤️", "👍", "🔥", "😂", "🤯", "😢"]

    /// Toggles `emoji` for `userId`. Tapping the same emoji removes it; tapping a different emoji replaces it.
    public static func toggled(
        current: [String: String]?,
        userId: String,
        emoji: String
    ) -> [String: String]? {
        guard !userId.isEmpty, !emoji.isEmpty else { return current }
        var map = current ?? [:]
        if map[userId] == emoji {
            map.removeValue(forKey: userId)
        } else {
            map[userId] = emoji
        }
        return map.isEmpty ? nil : map
    }

    /// Merges remote reactions with an active optimistic local override for `userId`
    /// so in-flight polls never revert the user's fresh reaction while still displaying peer reactions.
    public static func merged(
        remote: [String: String]?,
        hasPendingLocalOverride: Bool,
        localEmoji: String?,
        userId: String
    ) -> [String: String]? {
        guard hasPendingLocalOverride, !userId.isEmpty else { return remote }
        var map = remote ?? [:]
        if let localEmoji, !localEmoji.isEmpty {
            map[userId] = localEmoji
        } else {
            map.removeValue(forKey: userId)
        }
        return map.isEmpty ? nil : map
    }
}

// MARK: - Message Grouping & Date Separator Policy

public struct MessengerMessageStub: Equatable, Sendable {
    public let id: String
    public let senderId: String
    public let timestampMs: Int64
    public let hasReactions: Bool
    public let isPendingOrFailed: Bool

    public init(
        id: String,
        senderId: String,
        timestampMs: Int64,
        hasReactions: Bool,
        isPendingOrFailed: Bool
    ) {
        self.id = id
        self.senderId = senderId
        self.timestampMs = timestampMs
        self.hasReactions = hasReactions
        self.isPendingOrFailed = isPendingOrFailed
    }
}

public enum MessengerGroupingPolicy {
    public static let burstIntervalMs: Int64 = 60_000

    /// Shows the timestamp/read-receipt row on the final message of a same-sender 60s burst,
    /// or whenever the message has reactions or pending/failed delivery status.
    public static func shouldShowMeta(at index: Int, in items: [MessengerMessageStub]) -> Bool {
        guard items.indices.contains(index) else { return true }
        let current = items[index]
        if current.hasReactions || current.isPendingOrFailed {
            return true
        }
        let nextIndex = index + 1
        guard items.indices.contains(nextIndex) else {
            return true
        }
        let next = items[nextIndex]
        if next.senderId != current.senderId {
            return true
        }
        return (next.timestampMs - current.timestampMs) >= burstIntervalMs
    }

    /// Returns true when a calendar day divider should be inserted before `index`.
    public static func shouldShowDateSeparator(
        at index: Int,
        in items: [MessengerMessageStub],
        calendar: Calendar = .current
    ) -> Bool {
        guard items.indices.contains(index) else { return false }
        if index == 0 { return true }
        let prevDate = Date(timeIntervalSince1970: TimeInterval(items[index - 1].timestampMs) / 1000.0)
        let curDate = Date(timeIntervalSince1970: TimeInterval(items[index].timestampMs) / 1000.0)
        return !calendar.isDate(prevDate, inSameDayAs: curDate)
    }

    private static let dayMonthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMMM"
        return formatter
    }()

    private static let dayMonthYearFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMMM yyyy"
        return formatter
    }()

    public static func formatDateHeader(
        timestampMs: Int64,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1000.0)
        if calendar.isDate(date, inSameDayAs: now) {
            return "Сегодня"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Вчера"
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return sameYear
            ? dayMonthFormatter.string(from: date)
            : dayMonthYearFormatter.string(from: date)
    }
}


enum MessengerListState: Equatable {
    case idle, loading, ready, failed
}

enum MessengerConnection: Equatable {
    case offline, reconnecting, live

    init(network: Bool, socket: Bool) {
        self = !network ? .offline : socket ? .live : .reconnecting
    }

    var caption: String? {
        switch self {
        case .offline: return "Нет сети"
        case .reconnecting: return "Подключение"
        case .live: return nil
        }
    }
}

/// The keyboard already reduces the available height. Only the glass bar
/// itself occupies space inside that area. Its measured height includes padding.
enum ChatComposerLayout {
    static func horizontalMargin(focused: Bool) -> CGFloat { focused ? 16 : 26 }
    static let controlSize: CGFloat = 44
    static let arrowHitSlop: CGFloat = 6
    static let topSpacing: CGFloat = 6
    static let singleLineHeight = topSpacing + controlSize + bottomMargin(focused: false)

    static func bottomMargin(focused: Bool) -> CGFloat {
        focused ? 8 : 28
    }

    static func visibleBottom(height: CGFloat, barHeight: CGFloat) -> CGFloat {
        max(0, height - barHeight)
    }

    static func latestButtonBottom(visibleBottom: CGFloat) -> CGFloat? {
        let bottom = visibleBottom - 8
        // Leave room for the entire target and the unread badge.
        return bottom >= controlSize + 10 ? bottom + arrowHitSlop : nil
    }
}

enum ChatEndPosition: Equatable {
    case pending, gap, visible, partial, history

    init(distance: CGFloat) {
        if distance < -2 {
            self = .gap
        } else {
            self = distance <= 2 ? .visible : (MessengerTimelinePolicy.nearBottom(distance: distance) ? .partial : .history)
        }
    }
}

/// Keep the reader's intent separate from the position measured during layout.
/// A taller composer, a new bubble or a keyboard animation can briefly move
/// the last row offscreen. Only a drag or a quote jump can opt out of following.
struct MessengerTimelineViewport: Equatable {
    private(set) var followsLatest = true
    private(set) var isNearEnd = true
    private(set) var newMessagesCount = 0
    var hasNewMessages: Bool { newMessagesCount > 0 }
    private var navigating = false
    private(set) var target: String?

    func showsLatestButton(overflows: Bool, hasLaterPage: Bool) -> Bool {
        !followsLatest && (overflows || hasLaterPage || hasNewMessages)
    }

    static func badgeText(for count: Int) -> String? {
        guard count > 0 else { return nil }
        return count > 99 ? "99+" : "\(count)"
    }

    mutating func beginJump(_ id: String) {
        finishOpening()
        target = id
        followsLatest = false
        navigating = true
    }

    mutating func cancelJump() {
        target = nil
        navigating = false
    }

    mutating func noteNewMessages(_ count: Int = 1) {
        guard count > 0 else { return }
        newMessagesCount += count
    }

    private var canCorrectOpeningGap = true
    private var canRevealOpeningTail = true

    mutating func finishOpening() {
        canCorrectOpeningGap = false
        canRevealOpeningTail = false
    }

    // The safe-area inset and lazy row heights can settle in different passes.
    // Allow one adjustment in each direction, never chase a user's scroll.
    mutating func needsOpeningCorrection(_ position: ChatEndPosition, hasMessages: Bool) -> Bool {
        guard hasMessages, followsLatest, target == nil else { return false }
        switch position {
        case .gap:
            defer { canCorrectOpeningGap = false }
            return canCorrectOpeningGap
        case .partial, .history:
            defer { canRevealOpeningTail = false }
            return canRevealOpeningTail
        case .pending, .visible:
            return false
        }
    }

    mutating func beginNavigation() {
        target = nil
        finishOpening()
        navigating = true
        updateEndVisibility(isNearEnd)
    }

    mutating func endNavigation() {
        target = nil
        navigating = false
    }

    mutating func updateEndVisibility(_ nearEnd: Bool) {
        isNearEnd = nearEnd
        if nearEnd && target == nil {
            followsLatest = true
            newMessagesCount = 0
        } else if navigating {
            followsLatest = false
        }
    }

    mutating func returnToLatest() {
        target = nil
        navigating = false
        followsLatest = true
        newMessagesCount = 0
    }

    mutating func shouldRevealAppend(outgoing: Bool, initial: Bool, count: Int = 1) -> Bool {
        // The initial and size-change anchors already position the first batch.
        // A simultaneous scrollTo(edge:) can overshoot by the new bar inset.
        guard !initial else { return false }
        finishOpening()
        guard followsLatest else {
            if !outgoing {
                newMessagesCount += max(1, count)
            }
            return false
        }
        returnToLatest()
        return true
    }
}

enum MessengerTimelinePolicy {
    // Match chats/$chatId/messages/$messageId/text in database.rules.json.
    static let maxTextLength = 4000

    static func canSend(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.utf16.count <= maxTextLength
    }

    static func nearBottom(distance: CGFloat) -> Bool { distance <= 44 }


    // A GET is a snapshot. Replay only changes made since it started, including
    // deletes, read receipts and WebSocket deliveries. An unchanged local row
    // missing on the server really was removed, unless it is still queued.
    static func reconcile<Item: Identifiable & Equatable>(
        baseline: [Item], current: [Item], remote: [Item], pending: (Item) -> Bool
    ) -> [Item] {
        let before = Dictionary(baseline.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let local = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var result = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        for id in before.keys where local[id] == nil { result[id] = nil }
        for item in current where before[item.id] != item || (pending(item) && result[item.id] == nil) {
            result[item.id] = item
        }
        return Array(result.values)
    }
}

// MARK: - In-Chat Search Policy (Inline Telegram-Style Search)

public struct ChatSearchHit: Identifiable, Equatable, Sendable {
    public let id: String
    public let senderId: String
    public let timestampMs: Int64
    public let text: String
    public let isMediaOnly: Bool

    public init(
        id: String,
        senderId: String,
        timestampMs: Int64,
        text: String,
        isMediaOnly: Bool = false
    ) {
        self.id = id
        self.senderId = senderId
        self.timestampMs = timestampMs
        self.text = text
        self.isMediaOnly = isMediaOnly
    }
}

public enum ChatSearchMatcher {
    public static let pageMatchBatch = 25
    public static let maxPagesPerStep = 5

    public static func normalizedTerm(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func searchableText(
        text: String?,
        mediaTitle: String?,
        watchPartyTitle: String?
    ) -> String {
        [mediaTitle, watchPartyTitle, text]
            .compactMap { value -> String? in
                guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !trimmed.isEmpty else {
                    return nil
                }
                return trimmed
            }
            .joined(separator: "\n")
    }

    public static func matches(_ candidate: String, query: String) -> Bool {
        let term = normalizedTerm(query)
        guard !term.isEmpty else { return false }
        return candidate.localizedStandardContains(term)
    }

    /// Merges discovered hits deduplicated by message ID, sorted newest-first.
    public static func merge(_ existing: [ChatSearchHit], adding incoming: [ChatSearchHit]) -> [ChatSearchHit] {
        var map = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        for hit in incoming {
            map[hit.id] = hit
        }
        return map.values.sorted { lhs, rhs in
            if lhs.timestampMs != rhs.timestampMs { return lhs.timestampMs > rhs.timestampMs }
            return lhs.id > rhs.id
        }
    }
}

public struct InChatSearchState: Equatable, Sendable {
    public var query: String = ""
    public var hits: [ChatSearchHit] = []
    /// 0 = newest match (`hits.first`), `hits.count - 1` = oldest loaded match (`hits.last`).
    public var activeIndex: Int? = nil
    public var cursor: String? = nil
    public var isSearching: Bool = false
    public var isLoadingMore: Bool = false
    public var failed: Bool = false
    public var isOffline: Bool = false
    public var didFinishInitialScan: Bool = false
    public var isShowingResultsList: Bool = false

    public init() {}

    public var term: String { ChatSearchMatcher.normalizedTerm(query) }

    public var activeHit: ChatSearchHit? {
        guard let activeIndex, hits.indices.contains(activeIndex) else { return nil }
        return hits[activeIndex]
    }

    public var canStepNewer: Bool {
        guard let activeIndex else { return false }
        return activeIndex > 0
    }

    public var canStepOlder: Bool {
        guard let activeIndex else { return !hits.isEmpty || cursor != nil }
        return activeIndex + 1 < hits.count || cursor != nil
    }

    public var statusText: String {
        guard !term.isEmpty else { return "" }
        if !hits.isEmpty {
            let current = (activeIndex ?? 0) + 1
            return "\(current) из \(hits.count)\(cursor != nil ? "+" : "")"
        }
        if isSearching { return "Поиск…" }
        if isOffline { return "Нет сети · в кэше пусто" }
        if failed { return "Не удалось загрузить" }
        if didFinishInitialScan { return "Ничего не найдено" }
        return ""
    }

    public mutating func resetForNewTerm() {
        hits = []
        activeIndex = nil
        cursor = nil
        failed = false
        isOffline = false
        didFinishInitialScan = false
        isLoadingMore = false
        isShowingResultsList = false
        isSearching = !term.isEmpty
    }

    public mutating func applyBatch(
        _ incoming: [ChatSearchHit],
        nextCursor: String?,
        failed: Bool,
        isOffline: Bool,
        finished: Bool,
        replacing: Bool = false
    ) {
        let previousActiveId = activeHit?.id
        hits = ChatSearchMatcher.merge(replacing ? [] : hits, adding: incoming)
        cursor = nextCursor
        self.failed = failed
        self.isOffline = isOffline
        didFinishInitialScan = finished
        if finished || failed {
            isSearching = false
        }
        if let previousActiveId, let restored = hits.firstIndex(where: { $0.id == previousActiveId }) {
            activeIndex = restored
        } else if !hits.isEmpty {
            activeIndex = 0
        } else {
            activeIndex = nil
        }
    }

    /// Moves to a newer match (toward index 0).
    @discardableResult
    public mutating func stepNewer() -> ChatSearchHit? {
        guard let activeIndex, activeIndex > 0 else { return nil }
        let next = activeIndex - 1
        self.activeIndex = next
        return hits[next]
    }

    /// Moves to an older match (toward higher indices). Returns `nil` when caller should fetch older history via `cursor`.
    @discardableResult
    public mutating func stepOlder() -> ChatSearchHit? {
        guard !hits.isEmpty else { return nil }
        guard let activeIndex else {
            self.activeIndex = 0
            return hits[0]
        }
        let next = activeIndex + 1
        guard hits.indices.contains(next) else { return nil }
        self.activeIndex = next
        return hits[next]
    }

    @discardableResult
    public mutating func select(hitId: String) -> ChatSearchHit? {
        guard let index = hits.firstIndex(where: { $0.id == hitId }) else { return nil }
        activeIndex = index
        isShowingResultsList = false
        return hits[index]
    }

    public mutating func removeHit(id: String) {
        guard let removedIndex = hits.firstIndex(where: { $0.id == id }) else { return }
        hits.remove(at: removedIndex)
        if hits.isEmpty {
            activeIndex = nil
            isShowingResultsList = false
            return
        }
        guard let current = activeIndex else { return }
        if removedIndex < current {
            activeIndex = current - 1
        } else if removedIndex == current {
            activeIndex = min(current, hits.count - 1)
        }
    }
}

// MARK: - Messenger Categories & Channel Policy

public enum MessengerCategory: String, CaseIterable, Hashable, Identifiable, Sendable {
    case all = "Все"
    case direct = "Личные"
    case channels = "Каналы"

    public var id: Self { self }
    public var title: String { rawValue }

    public var icon: String {
        switch self {
        case .all: return "bubble.left.and.bubble.right.fill"
        case .direct: return "person.2.fill"
        case .channels: return "megaphone.fill"
        }
    }
}

public enum ChannelPolicy {
    // Match database.rules.json validation bounds.
    public static let maxNameLength = 120
    public static let maxDescriptionLength = 1000
    public static let maxPostTextLength = 4000

    public static func validateName(_ raw: String) -> (isValid: Bool, message: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return (false, "Введите название канала")
        }
        if trimmed.utf16.count > maxNameLength {
            return (false, "Название не должно превышать \(maxNameLength) символов")
        }
        return (true, nil)
    }

    public static func validateDescription(_ raw: String) -> (isValid: Bool, message: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.utf16.count > maxDescriptionLength {
            return (false, "Описание не должно превышать \(maxDescriptionLength) символов")
        }
        return (true, nil)
    }

    public static func formatSubscriberCount(_ count: Int) -> String {
        let safe = max(0, count)
        let mod10 = safe % 10
        let mod100 = safe % 100
        if mod10 == 1 && mod100 != 11 {
            return "\(safe) подписчик"
        } else if (2...4).contains(mod10) && !(12...14).contains(mod100) {
            return "\(safe) подписчика"
        } else {
            return "\(safe) подписчиков"
        }
    }

    public static func formatPostPreview(text: String?, mediaTitle: String?) -> String {
        if let title = mediaTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return boundedPreview("🎬 \(title)")
        }
        let cleanText = (text ?? "")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return boundedPreview(cleanText)
    }

    // Channel summaries have a smaller RTDB limit than the post itself.
    private static func boundedPreview(_ text: String) -> String {
        guard text.utf16.count > 1000 else { return text }
        var result = ""
        var remaining = 999
        for character in text {
            remaining -= character.utf16.count
            guard remaining >= 0 else { break }
            result.append(character)
        }
        return result + "…"
    }

    public static func isUnread(
        lastPostTimestampMs: Int64?,
        lastReadMs: Int64,
        ownerId: String,
        currentUserId: String
    ) -> Bool {
        guard !currentUserId.isEmpty, ownerId != currentUserId else { return false }
        guard let ts = lastPostTimestampMs, ts > 0 else { return false }
        return ts > lastReadMs
    }

    public static func shouldCountTowardBadge(isUnread: Bool, isMuted: Bool) -> Bool {
        isUnread && !isMuted
    }

    public static func muteDefaultsKey(accountId: String, channelId: String) -> String {
        "sloosh_channel_muted_v2_\(accountId.utf8.count):\(accountId)_\(channelId.utf8.count):\(channelId)"
    }

    public static func lastReadDefaultsKey(accountId: String) -> String {
        "sloosh_channel_last_read_v1_\(accountId)"
    }

    public struct FeedStub: Identifiable, Equatable, Sendable {
        public let id: String
        public let isChannel: Bool
        public let timestampMs: Int64

        public init(id: String, isChannel: Bool, timestampMs: Int64) {
            self.id = id
            self.isChannel = isChannel
            self.timestampMs = timestampMs
        }
    }

    public static func orderedFeed(
        _ items: [FeedStub],
        for category: MessengerCategory
    ) -> [FeedStub] {
        items
            .filter { item in
                switch category {
                case .all: return true
                case .direct: return !item.isChannel
                case .channels: return item.isChannel
                }
            }
            .sorted { lhs, rhs in
                if lhs.timestampMs != rhs.timestampMs { return lhs.timestampMs > rhs.timestampMs }
                return lhs.id < rhs.id
            }
    }
}
