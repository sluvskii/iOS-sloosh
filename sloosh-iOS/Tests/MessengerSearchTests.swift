import Foundation
import CoreGraphics

@main
struct MessengerSearchTests {
    static func main() throws {
        var count = 0
        func check(_ condition: Bool, _ description: String) {
            precondition(condition, "FAIL: \(description)")
            count += 1
        }

        // MARK: - 1. MessengerSearchQuery

        check(MessengerSearchQuery("").isEmpty, "Empty query")
        check(MessengerSearchQuery(" \n\t ").isEmpty, "Whitespace must not enter search mode")
        check(MessengerSearchQuery("  Анна \n").text == "Анна", "Trim both ends")
        check(MessengerSearchQuery(" @anna ") == MessengerSearchQuery("@anna"), "Equivalent queries share a task identity")
        check(MessengerSearchQuery("").matches(name: "Анна", tag: "@anna"), "Empty query shows conversations")
        check(MessengerSearchQuery("анНА").matches(name: "Анна Иванова", tag: "@other"), "Case-insensitive Cyrillic name")
        check(MessengerSearchQuery(" @ANNA ").matches(name: "Друг", tag: "@anna"), "Case-insensitive @tag with whitespace")
        check(MessengerSearchQuery("anna").matches(name: "Друг", tag: "@anna"), "Tag without @")
        check(MessengerSearchQuery("anna").matches(name: "Друг", tag: "anna"), "Stored tag without @")
        check(MessengerSearchQuery("смотрим").matches(name: "Друг", tag: "", message: "Смотрим фильм?"), "Message preview search")
        check(!MessengerSearchQuery("другой").matches(name: "Анна", tag: "@anna", message: "Привет"), "No match")
        check(!MessengerSearchQuery("@").matches(name: "Анна", tag: "@anna"), "Bare @ must not match all tags")
        check(!MessengerSearchQuery("!!!").matches(name: "Анна", tag: "@anna"), "Punctuation must not become an empty tag match")
        check(MessengerSearchQuery("!!!").matches(name: "Анна", tag: "@anna", message: "Привет!!!"), "Punctuation still searches literal message text")
        check(!MessengerSearchQuery("anna smith").matches(name: "Анна", tag: "@annasmith"), "Internal spaces are not silently erased")

        // MARK: - 2. MessengerSwipeReplyPolicy

        check(MessengerSwipeReplyPolicy.shouldLockHorizontal(translation: CGSize(width: -24, height: 4)), "Right-to-left horizontal drag locks swipe-to-reply")
        check(!MessengerSwipeReplyPolicy.shouldLockHorizontal(translation: CGSize(width: 24, height: 2)), "Left-to-right drag never intercepts interactive swipe-back")
        check(!MessengerSwipeReplyPolicy.shouldLockHorizontal(translation: CGSize(width: -18, height: 20)), "Diagonal vertical drag does not hijack scroll")
        check(MessengerSwipeReplyPolicy.shouldLockVertical(translation: CGSize(width: -4, height: 18)), "Vertical drag locks scroll axis")
        check(MessengerSwipeReplyPolicy.rubberBandOffset(rawTranslationX: 30) == 0, "Positive drag produces zero offset")
        check(MessengerSwipeReplyPolicy.rubberBandOffset(rawTranslationX: -40) == -40, "Drag within threshold tracks 1:1")
        let overDrag = MessengerSwipeReplyPolicy.rubberBandOffset(rawTranslationX: -180)
        check(overDrag < -MessengerSwipeReplyPolicy.triggerDistance && overDrag > -MessengerSwipeReplyPolicy.maxVisualOffset, "Over-drag applies smooth resistance below maxVisualOffset")
        check(MessengerSwipeReplyPolicy.badgeProgress(offsetX: -4) == 0, "Tiny jitter keeps reply badge hidden")
        check(MessengerSwipeReplyPolicy.badgeProgress(offsetX: -52) == 1, "Reaching trigger distance brings badge to full progress")
        check(MessengerSwipeReplyPolicy.shouldTriggerReply(offsetX: -52, predictedTranslationX: -52), "Crossing trigger distance activates reply")
        check(MessengerSwipeReplyPolicy.shouldTriggerReply(offsetX: -30, predictedTranslationX: -85), "Fast leftward flick activates reply")
        check(!MessengerSwipeReplyPolicy.shouldTriggerReply(offsetX: -20, predictedTranslationX: -24), "Short drag cancels reply cleanly")

        // MARK: - 3. MessageContextMenuLayout

        let topSource = CGRect(x: 20, y: 12, width: 200, height: 50)
        let topPlacement = MessageContextMenuLayout.resolve(
            sourceFrame: topSource,
            containerHeight: 844,
            safeTop: 59,
            safeBottom: 34,
            actionCount: 5
        )
        check(topPlacement.reactionBarOriginY >= 59 + MessageContextMenuLayout.edgePadding - 0.5, "Top-edge bubble shifts down so reaction bar stays inside safe top")
        check(!topPlacement.isBubbleClippedToMaxHeight, "Normal bubble is never clipped")

        let bottomSource = CGRect(x: 120, y: 760, width: 200, height: 60)
        let bottomPlacement = MessageContextMenuLayout.resolve(
            sourceFrame: bottomSource,
            containerHeight: 844,
            safeTop: 59,
            safeBottom: 34,
            actionCount: 5
        )
        let menuHeight = MessageContextMenuLayout.estimatedActionMenuHeight(actionCount: 5)
        check(bottomPlacement.actionMenuOriginY + menuHeight <= 844 - 34 - MessageContextMenuLayout.edgePadding + 0.5, "Bottom-edge bubble shifts up so action menu stays inside safe bottom")

        let giantSource = CGRect(x: 20, y: 120, width: 240, height: 700)
        let giantPlacement = MessageContextMenuLayout.resolve(
            sourceFrame: giantSource,
            containerHeight: 844,
            safeTop: 59,
            safeBottom: 34,
            actionCount: 5
        )
        check(giantPlacement.isBubbleClippedToMaxHeight, "Oversized bubble clips preview height so reactions and actions remain reachable")
        check(giantPlacement.reactionBarOriginY >= 59 + MessageContextMenuLayout.edgePadding - 0.5, "Giant bubble reaction bar stays visible")
        check(giantPlacement.actionMenuOriginY + menuHeight <= 844 - 34 - MessageContextMenuLayout.edgePadding + 0.5, "Giant bubble action menu stays visible")

        // MARK: - 4. MessengerReactionPolicy

        let r1 = MessengerReactionPolicy.toggled(current: nil, userId: "me", emoji: "❤️")
        check(r1 == ["me": "❤️"], "Toggling reaction on empty map adds emoji")
        let r2 = MessengerReactionPolicy.toggled(current: ["me": "❤️", "peer": "🔥"], userId: "me", emoji: "👍")
        check(r2 == ["me": "👍", "peer": "🔥"], "Changing reaction replaces mine while preserving peer reaction")
        let r3 = MessengerReactionPolicy.toggled(current: ["me": "👍"], userId: "me", emoji: "👍")
        check(r3 == nil, "Toggling same reaction removes it and returns nil when empty")
        let mergedKeep = MessengerReactionPolicy.merged(remote: ["peer": "😂"], hasPendingLocalOverride: true, localEmoji: "🔥", userId: "me")
        check(mergedKeep == ["peer": "😂", "me": "🔥"], "Pending local reaction merges with new peer reaction without flicker")
        let mergedRemove = MessengerReactionPolicy.merged(remote: ["me": "🔥", "peer": "😂"], hasPendingLocalOverride: true, localEmoji: nil, userId: "me")
        check(mergedRemove == ["peer": "😂"], "Pending local reaction removal stays removed until server catches up")

        // MARK: - 5. MessengerGroupingPolicy

        let baseMs: Int64 = 1_750_000_000_000
        let stubs = [
            MessengerMessageStub(id: "1", senderId: "me", timestampMs: baseMs, hasReactions: false, isPendingOrFailed: false),
            MessengerMessageStub(id: "2", senderId: "me", timestampMs: baseMs + 15_000, hasReactions: false, isPendingOrFailed: false),
            MessengerMessageStub(id: "3", senderId: "peer", timestampMs: baseMs + 25_000, hasReactions: true, isPendingOrFailed: false),
            MessengerMessageStub(id: "4", senderId: "peer", timestampMs: baseMs + 35_000, hasReactions: false, isPendingOrFailed: false)
        ]
        check(!MessengerGroupingPolicy.shouldShowMeta(at: 0, in: stubs), "First message in 60s same-sender burst hides redundant timestamp")
        check(MessengerGroupingPolicy.shouldShowMeta(at: 1, in: stubs), "Last message before sender change shows timestamp")
        check(MessengerGroupingPolicy.shouldShowMeta(at: 2, in: stubs), "Message with reactions always shows meta")
        check(MessengerGroupingPolicy.shouldShowMeta(at: 3, in: stubs), "Final message in list always shows meta")

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let nowDate = Date(timeIntervalSince1970: 1_750_000_000)
        let yesterdayDate = cal.date(byAdding: .day, value: -1, to: nowDate)!
        check(MessengerGroupingPolicy.formatDateHeader(timestampMs: Int64(nowDate.timeIntervalSince1970 * 1000), now: nowDate, calendar: cal) == "Сегодня", "Same-day header formats as Сегодня")
        check(MessengerGroupingPolicy.formatDateHeader(timestampMs: Int64(yesterdayDate.timeIntervalSince1970 * 1000), now: nowDate, calendar: cal) == "Вчера", "Previous-day header formats as Вчера")

        // A refresh can complete after a WebSocket event, deletion or offline send.
        struct Row: Identifiable, Equatable {
            let id: Int
            let body: String
            init(_ id: Int, _ body: String) { self.id = id; self.body = body }
        }
        let original = [Row(1, "original"), Row(2, "gone"), Row(3, "old"), Row(4, "queued"), Row(5, "old")]
        let current = [Row(1, "edited"), Row(3, "old"), Row(4, "queued"), Row(5, "old"), Row(6, "socket")]
        let remote = [Row(1, "original"), Row(2, "gone"), Row(5, "fresh"), Row(7, "remote")]
        let merged = MessengerTimelinePolicy.reconcile(
            baseline: original, current: current, remote: remote, pending: { $0.id == 4 }
        ).sorted { $0.id < $1.id }
        check(merged == [Row(1, "edited"), Row(4, "queued"), Row(5, "fresh"), Row(6, "socket"), Row(7, "remote")],
              "Stale snapshots preserve local edits and WebSocket appends, respect both deletions and keep queued sends")
        let empty = MessengerTimelinePolicy.reconcile(baseline: original, current: current, remote: [], pending: { $0.id == 4 })
        check(Set(empty.map(\.id)) == [1, 4, 6], "An empty server snapshot cannot erase concurrent changes")
        let echo = MessengerTimelinePolicy.reconcile(baseline: [], current: [Row(6, "socket")],
                                                   remote: [Row(6, "socket")], pending: { _ in false })
        check(echo.count == 1, "Duplicate echo has one stable row")
        let confirmed = MessengerTimelinePolicy.reconcile(baseline: current, current: current,
                                                         remote: [Row(4, "sent")], pending: { $0.id == 4 })
        check(confirmed == [Row(4, "sent")], "Server confirmation supersedes queued copy")
        check(MessengerConnection(network: false, socket: true) == .offline, "Reachability beats stale socket")
        check(MessengerConnection(network: true, socket: false) == .reconnecting, "Show connection in progress")
        check(MessengerConnection(network: true, socket: true).caption == nil, "Healthy transport shows peer status")
        var firstBatch = MessengerTimelineViewport()
        check(!firstBatch.shouldRevealAppend(outgoing: false, initial: true, count: 60) &&
              firstBatch.followsLatest && !firstBatch.hasNewMessages, "First page leaves scrolling to the native bottom anchor")
        firstBatch.beginJump("saved")
        check(!firstBatch.shouldRevealAppend(outgoing: true, initial: true) && firstBatch.target == "saved",
              "A restored bookmark survives the initial page")
        check(!firstBatch.shouldRevealAppend(outgoing: false, initial: false), "Reading history keeps position")
        check(MessengerTimelinePolicy.nearBottom(distance: -5) && !MessengerTimelinePolicy.nearBottom(distance: 100), "Bounce and history scroll")
        let restingBar = ChatComposerLayout.singleLineHeight
        let typingBar = ChatComposerLayout.topSpacing + ChatComposerLayout.controlSize + ChatComposerLayout.bottomMargin(focused: true)
        check(ChatComposerLayout.horizontalMargin(focused: false) == 26 && ChatComposerLayout.bottomMargin(focused: false) == 28 && restingBar == 78,
              "The resting chat bar clears the home indicator with generous margins")
        check(ChatComposerLayout.horizontalMargin(focused: true) == 16 && typingBar == 58 && ChatComposerLayout.controlSize == 44, "Typing keeps a compact gap above the keyboard")
        for (height, compactBar) in [(CGFloat(740), restingBar), (412, typingBar), (270, typingBar)] {
            for extra: CGFloat in [0, 48, 100, 148] { // preview, multiline, both
                let bar = compactBar + extra
                let edge = ChatComposerLayout.visibleBottom(height: height, barHeight: bar)
                check(edge + bar == height, "Only the measured bar is reserved above the device edge or keyboard")
                let arrow = ChatComposerLayout.latestButtonBottom(visibleBottom: edge)
                check(arrow == height - bar - 8 + ChatComposerLayout.arrowHitSlop, "Arrow clears the measured bar once, including reply and keyboard layouts")
                check((arrow ?? 0) - ChatComposerLayout.controlSize >= 10, "Full arrow and badge fit above the input")
                check(MessengerTimelinePolicy.nearBottom(distance: (height - bar) - edge) &&
                      !MessengerTimelinePolicy.nearBottom(distance: height - edge),
                      "A row obscured by the composer is not treated as fully visible")
            }
        }
        check(ChatComposerLayout.visibleBottom(height: 180, barHeight: 210) == 0,
              "A compact window with a tall preview cannot have a negative viewport")
        check(ChatComposerLayout.latestButtonBottom(visibleBottom: 61) == nil &&
              ChatComposerLayout.latestButtonBottom(visibleBottom: 62) == 60,
              "Hide the arrow rather than cover the input when there is too little space")
        check(ChatComposerLayout.controlSize + 2 * ChatComposerLayout.arrowHitSlop == 56 &&
              ChatComposerLayout.arrowHitSlop < 8, "Arrow hit area expands without reaching the composer")
        var shortFeed = MessengerTimelineViewport()
        shortFeed.beginNavigation()
        shortFeed.updateEndVisibility(false)
        check(!shortFeed.showsLatestButton(overflows: false, hasLaterPage: false),
              "A short channel does not flash an arrow during rubber-banding")
        check(shortFeed.showsLatestButton(overflows: false, hasLaterPage: true), "Keep a route out of a short history page")
        check(shortFeed.showsLatestButton(overflows: true, hasLaterPage: false), "A scrollable history keeps its arrow")
        shortFeed.updateEndVisibility(true)
        check(!shortFeed.showsLatestButton(overflows: true, hasLaterPage: false), "Hide the arrow at the end")
        var opening = MessengerTimelineViewport()
        let gap = ChatEndPosition(distance: -restingBar)
        check(gap == .gap && ChatEndPosition(distance: -0.5) == .visible, "Detect a bar-sized opening gap, ignore subpixel rounding")
        check(!opening.needsOpeningCorrection(gap, hasMessages: false), "Empty history cannot consume initial alignment")
        check(!opening.needsOpeningCorrection(.visible, hasMessages: true), "Do not move an aligned chat")
        check(opening.needsOpeningCorrection(gap, hasMessages: true), "Correct a late inset after the initial layout")
        check(!opening.needsOpeningCorrection(gap, hasMessages: true), "Only one correction per opening")
        var dragged = MessengerTimelineViewport()
        dragged.beginNavigation()
        dragged.endNavigation()
        check(!dragged.needsOpeningCorrection(gap, hasMessages: true), "Leave manual overscroll alone")
        check(ChatEndPosition(distance: 90) == .history, "History is not an opening gap")
        for distance: CGFloat in [3, 32, 44, 45, 136] {
            var card = MessengerTimelineViewport()
            let clipped = ChatEndPosition(distance: distance)
            check(clipped == (distance <= 44 ? .partial : .history), "Near the end is not aligned")
            check(!card.needsOpeningCorrection(.pending, hasMessages: true), "Wait for bookmark restoration")
            check(!card.needsOpeningCorrection(.visible, hasMessages: true), "An initially aligned card needs no scroll")
            card.updateEndVisibility(clipped != .history)
            check(card.needsOpeningCorrection(clipped, hasMessages: true), "Reveal the measured card tail")
            check(!card.needsOpeningCorrection(.partial, hasMessages: true), "No repeated tail correction")
            check(card.needsOpeningCorrection(gap, hasMessages: true), "A late bar inset can still settle")
            check(!card.needsOpeningCorrection(.history, hasMessages: true), "No oscillation")
        }
        var restored = MessengerTimelineViewport()
        restored.beginJump("bookmark")
        check(!restored.needsOpeningCorrection(.history, hasMessages: true), "Leave saved history alone")
        restored.updateEndVisibility(true)
        restored.beginNavigation()
        restored.endNavigation()
        check(restored.followsLatest, "A drag ending in the same near-end band releases the old bookmark")
        check(!dragged.needsOpeningCorrection(.partial, hasMessages: true), "No correction after manual scrolling")
        var viewport = MessengerTimelineViewport()
        viewport.updateEndVisibility(false) // keyboard opening or multiline composer
        check(viewport.followsLatest && !viewport.isNearEnd, "Keyboard layout alone cannot enter history or mark unseen messages read")
        for _ in 0..<12 {
            check(viewport.shouldRevealAppend(outgoing: true, initial: false), "Rapid sends stay attached to the bottom edge")
            viewport.updateEndVisibility(false)
        }
        check(viewport.followsLatest && !viewport.hasNewMessages, "No false down arrow during rapid sends")
        viewport.updateEndVisibility(true)
        viewport.beginNavigation()
        viewport.updateEndVisibility(MessengerTimelinePolicy.nearBottom(distance: -140))
        check(viewport.followsLatest, "Bottom overscroll keeps the arrow hidden")
        viewport.updateEndVisibility(false)
        viewport.endNavigation()
        check(!viewport.followsLatest && !viewport.isNearEnd, "Scroll into history detaches from the bottom")
        check(!viewport.shouldRevealAppend(outgoing: false, initial: false) && viewport.hasNewMessages && viewport.newMessagesCount == 1,
              "Incoming messages preserve the reader's position and increment the counter badge")
        check(!viewport.shouldRevealAppend(outgoing: false, initial: false, count: 3) && viewport.newMessagesCount == 4,
              "Batched incoming appends accumulate the exact unread count")
        viewport.noteNewMessages(2)
        check(viewport.newMessagesCount == 6 && MessengerTimelineViewport.badgeText(for: viewport.newMessagesCount) == "6",
              "Windowed real-time arrivals increment the numeric badge")
        check(MessengerTimelineViewport.badgeText(for: 0) == nil &&
              MessengerTimelineViewport.badgeText(for: 99) == "99" &&
              MessengerTimelineViewport.badgeText(for: 100) == "99+",
              "Counter badge formats 1...99 and caps at 99+")
        viewport.returnToLatest()
        check(viewport.followsLatest && !viewport.hasNewMessages && viewport.newMessagesCount == 0 && !viewport.isNearEnd,
              "Arrow reattaches, clears the counter badge, and does not signal a read before arrival")
        viewport.updateEndVisibility(true)
        viewport.beginNavigation() // quote
        viewport.updateEndVisibility(false)
        viewport.endNavigation()
        check(!viewport.followsLatest, "Quote jumps can leave the bottom")
        check(!viewport.shouldRevealAppend(outgoing: true, initial: false) && !viewport.followsLatest && viewport.newMessagesCount == 0,
              "Replying from history preserves the visible row without showing a fake incoming badge")
        viewport.beginJump("first")
        viewport.beginJump("second")
        viewport.updateEndVisibility(true)
        check(viewport.target == "second" && !viewport.followsLatest, "Newer jump supersedes the first while layout settles")
        viewport.beginNavigation()
        check(viewport.target == nil, "User drag cancels jump")
        viewport.updateEndVisibility(true)
        viewport.beginNavigation()
        viewport.updateEndVisibility(false)
        viewport.updateEndVisibility(true)
        viewport.endNavigation()
        check(viewport.followsLatest && viewport.isNearEnd, "Manual return to latest reattaches")
        check(MessengerTimelinePolicy.canSend(String(repeating: "я", count: 4000)), "Full-length Cyrillic message")
        check(!MessengerTimelinePolicy.canSend(String(repeating: "я", count: 4001)), "Over-limit draft stays unsent")
        check(!MessengerTimelinePolicy.canSend(String(repeating: "🎥", count: 2001)), "Account for UTF-16 surrogate pairs")
        check(!MessengerTimelinePolicy.canSend(" \n\t "), "Whitespace-only drafts cannot be sent")

        // MARK: - 6. Messenger Source Contracts

        let contentSource = try String(contentsOfFile: "sloosh/Sources/UI/Home/ContentView.swift", encoding: .utf8)
        check(contentSource.contains("Tab(value: .messenger)") && contentSource.contains("MessengerView()"), "Chats has a dedicated tab without the feed")
        check(contentSource.components(separatedBy: "selectedTab = .chatDestination").count == 3, "Chat and channel notifications both select the active messaging tab")
        check(contentSource.contains("if MomentsFeature.isEnabled && selectedTab == .home"), "Disabled feed cannot prefetch on Home")
        let feedSource = try String(contentsOfFile: "sloosh/Sources/Data/Repositories/ClipsRepository.swift", encoding: .utf8)
        check(feedSource.contains("func fetchFeed(forceRefresh: Bool = false) async {\n        guard MomentsFeature.isEnabled else { return }"), "Disabled feed refuses background refresh")
        check(!contentSource.contains(".sheet(item: $deepLinkManager.targetChatPeer)"), "Notifications route to real Messenger stack without modal chat sheet crutch")
        check(!contentSource.contains(".sheet(item: $deepLinkManager.targetChannel)"), "Channel notifications route to real Messenger stack without modal channel sheet crutch")

        let chatSource = try String(contentsOfFile: "sloosh/Sources/UI/Messenger/ChatDetailView.swift", encoding: .utf8)
        check(chatSource.contains(".nativeMessageContextMenu("), "ChatDetailView uses native iOS 26 context menu with inline emoji palette")
        check(chatSource.contains(".messageSwipeToReply"), "ChatDetailView enables native UIKit swipe-to-reply gesture")
        check(chatSource.contains("ForwardMessageSheet"), "ChatDetailView supports forwarding messages")
        check(chatSource.contains("enum ChatSheetDestination") && chatSource.contains(".sheet(item: $activeSheet"), "ChatDetailView consolidates all sheets into one modifier so MovieSelectorSheet never collides")
        check(chatSource.contains(".sharedBackgroundVisibility(.hidden)"), "ChatDetailView hides toolbar pill so header avatar stays a crisp circle")
        check(chatSource.contains("colorScheme == .dark ? Color.black"), "ChatDetailView uses true black background in dark mode for bubble contrast")
        check(chatSource.contains(".lineLimit(nil)") && chatSource.contains(".fixedSize(horizontal: false, vertical: true)"), "The message body requests unlimited, intrinsic height")
        check(!chatSource.contains("asyncAfter(deadline:") && chatSource.contains(".defaultScrollAnchor(viewport.followsLatest"), "Keyboard uses native anchoring, no delayed scroll")
        check(chatSource.contains("scrollPosition.scrollTo(edge: .bottom)") && !chatSource.contains("TimelineAnchor.end"),
              "Rapid sends and the down button use the native edge instead of a lazy spacer")
        check(chatSource.contains("content.frame(in: .named(ChatSpace.viewport))") && !chatSource.contains("contentInsets.bottom"),
              "End visibility is measured above the composer without counting safe-area insets twice")
        check(chatSource.contains(".scrollTargetLayout()") && chatSource.contains("scrollPosition.scrollTo(id: id, anchor: .center)"),
              "Quotes still address their individual rows")
        check(!chatSource.contains(".safeAreaInset(edge: .bottom") &&
              !chatSource.contains("bottomInset: composerHeight"),
              "Composer reserves its own safe area for the timeline and inline search")
        check(chatSource.contains(".ignoresSafeArea(.container, edges: .bottom)") &&
              chatSource.contains(".padding(.horizontal, ChatComposerLayout.horizontalMargin(focused: isInputFocused))") &&
              chatSource.contains(".padding(.bottom, ChatComposerLayout.bottomMargin(focused: isInputFocused))"),
              "Compact both margins while typing")
        check(!chatSource.contains(".padding(.bottom, composerHeight)") &&
              chatSource.contains("barHeight: composerHeight"),
              "Bar height only measures visibility, not button padding")
        check(chatSource.contains("GlassEffectContainer(spacing: 8) {\n                attachmentAndTextField") &&
              chatSource.components(separatedBy: "in: composerGlass)").count == 3,
              "Attachment and text field share the player-style glass container, leaving send independent")
        check(chatSource.contains("repo.retrySendMessage(") && !chatSource.contains("updatedMsg.timestampMs ="), "Retry uses the durable original message")
        check(!chatSource.contains("iMessageReactionPickerView"), "Legacy two-step reaction picker is removed")

        let channelSource = try String(contentsOfFile: "sloosh/Sources/UI/Messenger/ChannelDetailView.swift", encoding: .utf8)
        check(channelSource.contains("enum ChannelSheetDestination") && channelSource.contains(".sheet(item: $activeSheet"), "ChannelDetailView consolidates all sheets into one modifier")
        check(channelSource.contains("ForwardMessageSheet"), "ChannelDetailView supports forwarding posts")
        check(channelSource.contains(".sharedBackgroundVisibility(.hidden)"), "ChannelDetailView hides toolbar pill so channel avatar stays circular")

        let postRowSource = try String(contentsOfFile: "sloosh/Sources/UI/Messenger/ChannelPostRowView.swift", encoding: .utf8)
        check(postRowSource.contains(".nativeMessageContextMenu("), "ChannelPostRowView uses native iOS 26 context menu with inline emoji palette")

        let overlaySource = try String(contentsOfFile: "sloosh/Sources/UI/Messenger/MessageContextMenuOverlay.swift", encoding: .utf8)
        check(overlaySource.contains(".pickerStyle(.palette)"), "Native context menu embeds horizontal emoji reaction palette")
        check(overlaySource.contains("UIGestureRecognizerRepresentable"), "Swipe-to-reply uses native UIKit pan gesture so ScrollView never wobbles or sticks")

        let repoSource = try String(contentsOfFile: "sloosh/Sources/Data/Repositories/MessengerRepository.swift", encoding: .utf8)
        let socketSource = try String(contentsOfFile: "sloosh/Sources/Data/Network/SlooshRealtimeClient.swift", encoding: .utf8)
        check(socketSource.contains("!isConnecting, webSocketTask == nil") &&
              socketSource.contains("guard !Task.isCancelled, self.webSocketTask === task else { return }"),
              "Repeated connects preserve the active handshake and stale receives are ignored")
        check(socketSource.contains("Task.sleep(for: .seconds(12))") &&
              socketSource.contains("error: URLError(.timedOut)"), "The first hello has a bounded wait")
        let polling = chatSource.components(separatedBy: "private func observeConversation(").last?.components(separatedBy: "private func observePeer(").first ?? ""
        check(polling.contains("repo.refreshMessages") && !polling.contains("UserPresenceService"),
              "Presence and typing do not delay the next message refresh")
        check(repoSource.contains("self.listState = .failed") && repoSource.contains("self.listState = .ready"),
              "The conversation list has distinct failure and success outcomes")
        check(repoSource.contains("messageDeliveryPublisher"), "MessengerRepository publishes instant delivery confirmation")
        check(repoSource.contains("func forwardMessage(") && repoSource.contains("func forwardChannelPost("), "MessengerRepository implements message and channel post forwarding")
        check(repoSource.contains("func editMessage("), "MessengerRepository implements synced message editing")

        // MARK: - 7. Inline Telegram-Style In-Chat Search

        check(ChatSearchMatcher.normalizedTerm("  Кино \n") == "Кино", "Search term trims whitespace")
        check(ChatSearchMatcher.searchableText(text: "Смотрим?", mediaTitle: "Интерстеллар", watchPartyTitle: nil) == "Интерстеллар\nСмотрим?", "Searchable text includes media title and caption")
        check(ChatSearchMatcher.matches("Интерстеллар\nСмотрим?", query: "интер"), "Case-insensitive Cyrillic match on media title")
        check(!ChatSearchMatcher.matches("Привет", query: "   "), "Whitespace-only query never matches")

        let hit1 = ChatSearchHit(id: "msg_100", senderId: "a", timestampMs: 100, text: "старый фильм")
        let hit2 = ChatSearchHit(id: "msg_200", senderId: "b", timestampMs: 200, text: "средний фильм")
        let hit3 = ChatSearchHit(id: "msg_300", senderId: "a", timestampMs: 300, text: "новый фильм")
        let mergedHits = ChatSearchMatcher.merge([hit1, hit3], adding: [hit2, ChatSearchHit(id: "msg_100", senderId: "a", timestampMs: 100, text: "обновлённый фильм")])
        check(mergedHits.map(\.id) == ["msg_300", "msg_200", "msg_100"], "Merged hits stay deduplicated and sorted newest-first")
        check(mergedHits.last?.text == "обновлённый фильм", "Incoming remote hit supersedes older cached copy")

        var search = InChatSearchState()
        search.query = "фильм"
        search.resetForNewTerm()
        check(search.isSearching && search.statusText == "Поиск…", "Initial search shows progress text")
        search.applyBatch([hit3, hit2], nextCursor: "msg_200", failed: false, isOffline: false, finished: false)
        check(search.activeHit?.id == "msg_300" && search.statusText == "1 из 2+", "First match selects newest hit and marks pending history with +")
        check(!search.canStepNewer && search.canStepOlder, "Newest match disables down arrow and enables up arrow")
        check(search.stepOlder()?.id == "msg_200" && search.statusText == "2 из 2+", "Up arrow advances to older match")
        check(search.stepOlder() == nil && search.canStepOlder, "Past oldest loaded hit triggers pagination when cursor exists")
        search.applyBatch([hit1], nextCursor: nil, failed: false, isOffline: false, finished: true)
        check(search.activeHit?.id == "msg_200" && search.statusText == "2 из 3", "Pagination preserves active hit and removes + at end")
        check(search.stepOlder()?.id == "msg_100" && !search.canStepOlder, "Reaching final match disables up arrow")
        check(search.stepNewer()?.id == "msg_200" && search.canStepNewer, "Down arrow steps back to newer match")
        search.isShowingResultsList = true
        check(search.select(hitId: "msg_300")?.id == "msg_300" && !search.isShowingResultsList, "Selecting hit from inline list jumps and closes list")
        search.removeHit(id: "msg_300")
        check(search.activeHit?.id == "msg_200" && search.hits.count == 2, "Deleting active hit clamps cleanly to next match")
        search.removeHit(id: "msg_200")
        search.removeHit(id: "msg_100")
        check(search.activeHit == nil && search.statusText == "Ничего не найдено", "Deleting final hit shows empty state")

        search.applyBatch([hit3, hit2], nextCursor: nil, failed: false, isOffline: false, finished: false)
        search.applyBatch([hit2], nextCursor: nil, failed: false, isOffline: false, finished: true, replacing: true)
        check(search.hits.count == 1 && search.activeHit?.id == hit2.id, "Completed scan removes stale cached hit")

        var offlineSearch = InChatSearchState()
        offlineSearch.query = "тест"
        offlineSearch.resetForNewTerm()
        offlineSearch.applyBatch([], nextCursor: nil, failed: false, isOffline: true, finished: true)
        offlineSearch.isSearching = false
        check(offlineSearch.statusText == "Нет сети · в кэше пусто", "Offline empty search reports honest cache message")

        // Inline search source contracts (no separate search sheet or toolbar magnifying glass in ChatDetailView)
        check(!chatSource.contains("case search"), "ChatDetailView removes modal search sheet case")
        check(!chatSource.contains("ConversationSearchView"), "ChatDetailView does not present ConversationSearchView sheet")
        check(!chatSource.contains("Image(systemName: \"magnifyingglass\")"), "ChatDetailView removes trailing toolbar magnifying glass button")
        check(chatSource.contains(".onLongPressGesture(minimumDuration: 0.42"), "Peer header long-press triggers inline search")
        check(chatSource.contains(".safeAreaBar(edge: .top, spacing: 0)"), "Inline search bar uses native top safeAreaBar")
        check(chatSource.contains("ChatInlineSearchBar(") && chatSource.contains("ChatInlineSearchFooter(") && chatSource.contains("ChatInlineSearchResultsOverlay("),
              "ChatDetailView mounts inline bar, footer controls, and in-chat results overlay")
        let inlineSearchSource = try String(contentsOfFile: "sloosh/Sources/UI/Messenger/ChatInlineSearchView.swift", encoding: .utf8)
        check(!inlineSearchSource.contains(".ultraThinMaterial"), "ChatInlineSearchView never uses .ultraThinMaterial")
        check(!inlineSearchSource.contains("design: .rounded"), "ChatInlineSearchView never uses rounded font design")
        check(!inlineSearchSource.contains("UIImpactFeedbackGenerator") && !inlineSearchSource.contains("UISelectionFeedbackGenerator"),
              "ChatInlineSearchView never uses raw haptic generators")

        // MARK: - 8. Messenger Categories & Channel Refactoring Contracts

        check(MessengerCategory.allCases == [.all, .direct, .channels], "Messenger exposes Все, Личные, Каналы categories")
        check(!ChannelPolicy.validateName("   ").isValid, "Blank channel name is rejected")
        check(!ChannelPolicy.validateName(String(repeating: "а", count: 121)).isValid, "Channel name respects 120 char RTDB limit")
        check(ChannelPolicy.validateName("Киноклуб sloosh").isValid, "Valid channel name passes")
        check(!ChannelPolicy.validateDescription(String(repeating: "б", count: 1001)).isValid, "Channel description respects 1000 char RTDB limit")
        check(ChannelPolicy.formatSubscriberCount(0) == "0 подписчиков", "Zero subscribers declension")
        check(ChannelPolicy.formatSubscriberCount(1) == "1 подписчик", "Singular subscriber declension")
        check(ChannelPolicy.formatSubscriberCount(3) == "3 подписчика", "Few subscribers declension")
        check(ChannelPolicy.formatSubscriberCount(12) == "12 подписчиков", "Teens subscribers declension")
        check(ChannelPolicy.formatSubscriberCount(21) == "21 подписчик", "21 subscribers declension")
        check(ChannelPolicy.formatPostPreview(text: "Текст", mediaTitle: "Интерстеллар") == "🎬 Интерстеллар", "Media post preview takes precedence")
        check(ChannelPolicy.formatPostPreview(text: "Первая\nвторая", mediaTitle: nil) == "Первая вторая", "Text post preview flattens newlines")

        check(ChannelPolicy.isUnread(lastPostTimestampMs: 200, lastReadMs: 100, ownerId: "other", currentUserId: "me"), "Newer post from another owner is unread")
        check(!ChannelPolicy.isUnread(lastPostTimestampMs: 200, lastReadMs: 100, ownerId: "me", currentUserId: "me"), "Own channel posts never count as unread")
        check(!ChannelPolicy.isUnread(lastPostTimestampMs: 100, lastReadMs: 100, ownerId: "other", currentUserId: "me"), "Already read channel post is not unread")
        check(!ChannelPolicy.shouldCountTowardBadge(isUnread: true, isMuted: true), "Muted channel never inflates tab bar badge")
        check(ChannelPolicy.shouldCountTowardBadge(isUnread: true, isMuted: false), "Unmuted unread channel counts toward badge")
        check(ChannelPolicy.muteDefaultsKey(accountId: "u1", channelId: "c1") != ChannelPolicy.muteDefaultsKey(accountId: "u2", channelId: "c1"),
              "Channel mute preferences are isolated per account")

        let stubsFeed: [ChannelPolicy.FeedStub] = [
            .init(id: "chat_old", isChannel: false, timestampMs: 100),
            .init(id: "ch_mid", isChannel: true, timestampMs: 200),
            .init(id: "chat_new", isChannel: false, timestampMs: 300),
        ]
        check(ChannelPolicy.orderedFeed(stubsFeed, for: .all).map(\.id) == ["chat_new", "ch_mid", "chat_old"], "Unified feed interleaves chats and channels chronologically")
        check(ChannelPolicy.orderedFeed(stubsFeed, for: .direct).map(\.id) == ["chat_new", "chat_old"], "Direct tab shows only chats")
        check(ChannelPolicy.orderedFeed(stubsFeed, for: .channels).map(\.id) == ["ch_mid"], "Channels tab shows only channels")

        let messengerSource = try String(contentsOfFile: "sloosh/Sources/UI/Messenger/MessengerView.swift", encoding: .utf8)
        check(messengerSource.contains("ToolbarSectionMenu(") && messengerSource.contains("HorizontalGallerySwipeAttachment("),
              "MessengerView uses Home-style category menu and horizontal swipe engine")
        check(messengerSource.contains("ChannelEditorSheet(") && messengerSource.contains("MessengerChannelRow("),
              "MessengerView integrates unified channel creation and channel rows")
        check(!messengerSource.contains("return \"Чаты\""),
              "MessengerView hides redundant Чаты subtitle under the category header when connected")

        let channelInfoSource = try String(contentsOfFile: "sloosh/Sources/UI/Messenger/ChannelInfoView.swift", encoding: .utf8)
        check(channelInfoSource.contains("repo.setChannelMuted(") && channelInfoSource.contains("ChannelEditorSheet("),
              "ChannelInfoView persists mute state and reuses unified ChannelEditorSheet")
        check(!channelInfoSource.contains("func declensionSubscribers("), "Duplicate subscriber declension removed from ChannelInfoView")

        check(!channelSource.contains("ConversationSearchView") && !channelSource.contains("case search"),
              "ChannelDetailView replaces modal search sheet with inline search")
        check(channelSource.contains("ChatInlineSearchBar(") && channelSource.contains("onChannelDeleted:"),
              "ChannelDetailView uses inline search and pops cleanly on deletion")
        check(channelSource.contains(".ignoresSafeArea(.container, edges: .bottom)") &&
              channelSource.contains("ChatComposerLayout.horizontalMargin(focused: isInputFocused)") &&
              channelSource.contains("ChatComposerLayout.bottomMargin(focused: isInputFocused)") &&
              channelSource.contains("GlassEffectContainer(spacing: 8) {\n                attachmentAndTextField") &&
              channelSource.contains("MessengerLatestButton("), "Channel uses shared latest button")
        check(messengerSource.contains("MessengerTimelineViewport.badgeText(for: count)") &&
              messengerSource.contains(".glassEffect(.regular.interactive(), in: Circle())") &&
              messengerSource.contains(".blur(radius: show || reduceMotion ? 0 : 14)") &&
              messengerSource.contains(".padding(ChatComposerLayout.arrowHitSlop)"), "Shared glass arrow, badge and HUD transition")
        check(messengerSource.contains("if scroll.isDecelerating { scroll.stopScrollingAndZooming() }") &&
              messengerSource.contains("if pressed { motion.stopMomentum() }") &&
              messengerSource.contains("motion.stopMomentum()\n            action()"),
              "Interrupt inertia on press and on direct accessibility activation")
        for screen in [chatSource, channelSource] {
            check(screen.contains(".background(MessengerTimelineMarker(motion: timelineMotion)") &&
                  screen.contains("motion: timelineMotion,"), "The arrow targets its own timeline")
            let arrow = screen.components(separatedBy: "return MessengerLatestButton(").last?.components(separatedBy: "private func ").first ?? ""
            check(arrow.components(separatedBy: ".scrollTo(").count == 2 &&
                  arrow.contains(".easeInOut(duration: 0.42)") && arrow.contains(".scrollTo(id: lastID, anchor: .bottom)") &&
                  !arrow.contains("completion:") && !arrow.contains("viewport.returnToLatest()"),
                  "One animated row target with no instant fallback or premature arrival")
            check(screen.contains(".scrollEdgeEffectStyle(.soft, for: .all)") &&
                  screen.components(separatedBy: ".safeAreaBar(edge: .bottom, spacing: 0)").count == 2 &&
                  !screen.contains(".alignmentGuide(.top) { $0[.bottom] }") &&
                  screen.contains("ChatComposerLayout.latestButtonBottom(visibleBottom: visibleBottom)") &&
                  screen.contains(".frame(width: bounds.size.width, height: buttonBottom, alignment: .bottomTrailing)") &&
                  !screen.contains(".padding(.bottom, composerHeight)") &&
                  screen.contains(".scrollTo(id: lastID, anchor: .bottom)") &&
                  !screen.contains(".scrollEdgeEffectHidden(") &&
                  !screen.contains(".blurredBottomClearTop") &&
                  screen.contains(".glassEffectID(\"textField\", in: composerGlass)"),
                  "Native soft scroll edge and glass composer without a second bottom blur")
        }

        let pinnedSource = try String(contentsOfFile: "sloosh/Sources/UI/Messenger/PinnedPostBar.swift", encoding: .utf8)
        check(!pinnedSource.contains("Color.white.opacity(0.06)"), "PinnedPostBar removes redundant dark-only backing fill under Liquid Glass")

        let editorSource = try String(contentsOfFile: "sloosh/Sources/UI/Messenger/ChannelEditorSheet.swift", encoding: .utf8)
        check(!editorSource.contains(".ultraThinMaterial") && !editorSource.contains("design: .rounded"),
              "ChannelEditorSheet obeys UI design rules")

        let longPreview = ChannelPolicy.formatPostPreview(text: String(repeating: "я", count: 1001), mediaTitle: nil)
        check(longPreview.utf16.count == 1000 && longPreview.hasSuffix("…"), "Channel preview fits RTDB")
        check(ChannelPolicy.formatPostPreview(text: nil, mediaTitle: String(repeating: "🎬", count: 700)).utf16.count <= 1000, "Movie preview respects UTF16 limit")
        print("PASS: \(count) messenger search, interaction, and contract cases")
    }
}
