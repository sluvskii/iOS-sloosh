import SwiftUI
import UIKit

public struct ChatDetailView: View {
    public let peerUser: SlooshUser

    private let repo = MessengerRepository.shared
    // Build quote lookup and grouping once per timeline mutation, never per keystroke.
    private struct Timeline {
        let messages: [ChatMessage]
        let byId: [String: ChatMessage]
        let stubs: [MessengerMessageStub]

        init(_ messages: [ChatMessage]) {
            self.messages = messages
            byId = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            stubs = messages.map { msg in
                MessengerMessageStub(
                    id: msg.id, senderId: msg.senderId, timestampMs: msg.timestampMs,
                    hasReactions: msg.reactions?.isEmpty == false,
                    isPendingOrFailed: msg.deliveryStatus == .sending || msg.deliveryStatus == .failed
                )
            }
        }
    }

    @State private var timeline: Timeline
    private var messages: [ChatMessage] {
        get { timeline.messages }
        nonmutating set { timeline = Timeline(newValue) }
    }

    @State private var composer: ComposerBuffer<MediaCardPayload>
    private var messageText: String {
        get { composer.value.text }
        nonmutating set { composer.value.text = newValue }
    }
    @ObservedObject private var connection = MessengerConnectionMonitor.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var viewport = MessengerTimelineViewport()
    @State private var timelineOverflows = false
    @State private var composerHeight = ChatComposerLayout.singleLineHeight
    @State private var history = HistoryWindow()
    @State private var navigationTask: Task<Void, Never>?
    @State private var pageTask: Task<Void, Never>?
    @State private var scrollingHistory = false
    @State private var manualScrollGeneration = 0
    @State private var pageFailed = false
    @State private var expandedTail: String?
    @State private var didRestore = false
    @State private var isSearchingInChat = false
    @State private var searchState = InChatSearchState()
    @State private var lastSearchedTerm = ""
    @State private var searchGeneration = 0
    @State private var searchTask: Task<Void, Never>?
    @State private var isPressingHeader = false
    private var bookmarkKey: String {
        MessageReliability.key(owner: composer.owner, kind: "chat_position", destination: peerUser.id)
    }
    @State private var scrollPosition = ScrollPosition(idType: String.self)
    @State private var visible = false
    @State private var refreshFailed = false
    @State private var retryGeneration = 0
    @State private var fallbackTyping = false

    private struct ChatSession: Equatable {
        let active: Bool
        let chatId: String
        let connection: MessengerConnection
        let retry: Int
    }

    private var session: ChatSession {
        ChatSession(active: visible && scenePhase == .active && activePlayerConfig == nil &&
                    selectedClipForPlayback == nil && activeSheet == nil,
                    chatId: currentChatId, connection: connection.state, retry: retryGeneration)
    }

    private enum ChatSheetDestination: Identifiable {
        case movieSelector
        case forward(ForwardPayload)
        case directPlay(MediaCardPayload)

        var id: String {
            switch self {
            case .movieSelector:
                return "movieSelector"
            case .forward(let payload):
                return "forward_\(payload.id)"
            case .directPlay(let media):
                return "directPlay_\(media.id)"
            }
        }
    }

    private enum ChatCoverDestination: Identifiable {
        case player(PlayerConfig)
        case clip(MovieClip)

        var id: String {
            switch self {
            case .player(let config): return "player_\(config.id)"
            case .clip(let clip): return "clip_\(clip.id)"
            }
        }
    }

    private var activeChatCover: Binding<ChatCoverDestination?> {
        Binding(
            get: {
                if let config = activePlayerConfig { return .player(config) }
                if let clip = selectedClipForPlayback { return .clip(clip) }
                return nil
            },
            set: { newValue in
                switch newValue {
                case .player(let config):
                    selectedClipForPlayback = nil
                    activePlayerConfig = config
                case .clip(let clip):
                    activePlayerConfig = nil
                    selectedClipForPlayback = clip
                case .none:
                    activePlayerConfig = nil
                    selectedClipForPlayback = nil
                }
            }
        )
    }

    @State private var selectedMovieIdForDetails: String? = nil
    @State private var activeSheet: ChatSheetDestination? = nil
    @State private var selectedClipForPlayback: MovieClip? = nil
    @State private var pendingPlayerConfig: PlayerConfig? = nil
    @State private var activePlayerConfig: PlayerConfig? = nil
    @State private var isShowingInfo: Bool = false

    @State private var replyingMessage: ChatMessage? = nil
    @State private var isSavingEdit = false
    @State private var editingMessage: ChatMessage? = nil

    @State private var highlightedMessageId: String? = nil
    @State private var highlightResetTask: Task<Void, Never>? = nil
    @State private var pendingReactionOverrides: [String: String] = [:]

    @Namespace private var composerGlass
    @FocusState private var isInputFocused: Bool
    @FocusState private var isSearchFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    public init(peerUser: SlooshUser) {
        self.peerUser = peerUser
        _composer = State(initialValue: ComposerBuffer(owner: AuthRepository.shared.currentUser?.id ?? "", kind: "chat", destination: peerUser.id))
        let chatId = MessengerRepository.shared.getOrCreateChatId(peerUserId: peerUser.id)
        var window = HistoryWindow()
        _timeline = State(initialValue: Timeline(window.select(MessengerRepository.shared.recentMessages(chatId: chatId))))
        _history = State(initialValue: window)
    }

    private var chatCanvasBackground: Color {
        colorScheme == .dark ? Color.black : Color(UIColor.systemGroupedBackground)
    }

    private var currentUserId: String {
        AuthRepository.shared.currentUser?.id ?? ""
    }

    private var currentChatId: String {
        repo.getOrCreateChatId(peerUserId: peerUser.id)
    }

    public var body: some View {
        ZStack {
            chatCanvasBackground.ignoresSafeArea()

            // Extend to the device edge but keep system keyboard avoidance.
            messageList
                .ignoresSafeArea(.container, edges: .bottom)
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(peerUser.displayTitle)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    ChatPeerStatus(peer: peerUser, chatId: currentChatId, connection: connection.displayState,
                                   fallbackTyping: fallbackTyping, refreshFailed: refreshFailed)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .scaleEffect(isPressingHeader && !reduceMotion ? 0.96 : 1.0)
                .opacity(isPressingHeader ? 0.72 : 1.0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isPressingHeader)
                .onTapGesture {
                    isSearchFocused = false
                    isShowingInfo = true
                }
                .onLongPressGesture(minimumDuration: 0.42, maximumDistance: 24) {
                    isPressingHeader = false
                    if isSearchingInChat {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) {
                            searchState.isShowingResultsList = false
                        }
                        isSearchFocused = true
                    } else {
                        beginInChatSearch()
                    }
                } onPressingChanged: { pressing in
                    isPressingHeader = pressing
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Открыть профиль собеседника. Удерживайте для поиска в чате.")
                .accessibilityAction(named: "Поиск в чате") {
                    beginInChatSearch()
                }
            }
            .sharedBackgroundVisibility(.hidden)

            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isSearchFocused = false
                    isShowingInfo = true
                } label: {
                    ChatPeerAvatar(peer: peerUser, connected: connection.state != .offline)
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .frame(width: 44, height: 44)
                .accessibilityLabel("Профиль: \(peerUser.displayTitle)")
            }
            .sharedBackgroundVisibility(.hidden)
        }
        .toolbarVisibility(.hidden, for: .tabBar)
        .navigationDestination(isPresented: $isShowingInfo) {
            ChatInfoView(peerUser: peerUser)
        }
        .navigationDestination(item: $selectedMovieIdForDetails) { movieId in
            DetailsView(movieId: movieId, navigationTransitionID: nil, navigationTransitionNamespace: nil)
        }
        .sheet(item: $activeSheet, onDismiss: {
            if let pending = pendingPlayerConfig {
                pendingPlayerConfig = nil
                activePlayerConfig = pending
            }
        }) { sheet in
            switch sheet {
            case .movieSelector:
                MovieSelectorSheet { selected in
                    sendMediaCard(selected)
                }
            case .forward(let payload):
                ForwardMessageSheet(payload: payload)
            case .directPlay(let media):
                HomeDirectPlayWrapper(movieId: media.mediaId, fallbackTitle: media.title) { config in
                    pendingPlayerConfig = config
                    activeSheet = nil
                }
            }
        }
        .fullScreenCover(item: activeChatCover, onDismiss: {
            activePlayerConfig = nil
            selectedClipForPlayback = nil
        }) { cover in
            switch cover {
            case .player(let config):
                PlayerView(config: config)
                    .preferredColorScheme(.dark)
                    .environment(\.colorScheme, .dark)
            case .clip(let clip):
                let fullClip = ClipsRepository.shared.clips.first(where: { $0.id == clip.id }) ?? clip
                ClipsFeedView(customClips: [fullClip], initialClipId: fullClip.id, isModal: true)
                    .preferredColorScheme(.dark)
                    .environment(\.colorScheme, .dark)
            }
        }
        .onReceive(repo.messageDeliveryPublisher) { event in
            guard event.chatId == currentChatId else { return }
            if let idx = self.messages.firstIndex(where: { $0.id == event.messageId }) {
                if self.messages[idx].deliveryStatus != event.status {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        self.messages[idx].deliveryStatus = event.status
                    }
                }
            }
        }
        .onReceive(repo.realtimeChatEventPublisher) { event in
            guard event.chatId == currentChatId else { return }
            guard session.active else { return }
            if event.action == "message" && event.senderUid == peerUser.id {
                fallbackTyping = false
                if history.upper != nil { viewport.noteNewMessages() }
            }
            syncMessages(remoteList: repo.loadMessagesFromDisk(chatId: event.chatId))
        }
        .onAppear {
            visible = true
            if !didRestore {
                didRestore = true
                if let row = UserDefaults.standard.string(forKey: bookmarkKey),
                   let window = HistoryWindow.around(row, in: repo.loadMessagesFromDisk(chatId: currentChatId)) {
                    viewport.beginJump(row)
                    history = window
                    syncMessages(remoteList: repo.loadMessagesFromDisk(chatId: currentChatId))
                    scrollPosition.scrollTo(id: row, anchor: .top)
                }
            }
        }
        .task(id: session) {
            let current = session
            guard current.active else { return }
            repo.setActiveChat(current.chatId)
            syncMessages(remoteList: repo.loadMessagesFromDisk(chatId: current.chatId))
            guard current.connection != .offline else { return }
            UserPresenceService.shared.subscribe(uids: [peerUser.id])
            if current.connection == .live { SlooshRealtimeClient.shared.queryPresence(uids: [peerUser.id]) }
            await observeConversation(current)
        }
        .task(id: session) {
            let current = session
            guard current.active, current.connection != .offline else { return }
            await observePeer(current)
        }
        .task(id: session) {
            let current = session
            guard current.active, current.connection == .reconnecting else { return }
            while !Task.isCancelled && session == current {
                let typing = await UserPresenceService.shared.isPeerTyping(chatId: current.chatId, peerUserId: peerUser.id)
                guard !Task.isCancelled, session == current else { return }
                fallbackTyping = typing
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onChange(of: session) { previous, next in
            fallbackTyping = false
            if !next.active || next.connection == .offline {
                UserPresenceService.shared.clearTyping(chatId: previous.chatId, peerUserId: peerUser.id)
            }
            if !next.active { repo.clearActiveChat(previous.chatId) }
        }
        .onChange(of: messageText) { _, value in
            if session.active && isInputFocused && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                UserPresenceService.shared.sendTyping(chatId: currentChatId, peerUserId: peerUser.id)
            } else {
                UserPresenceService.shared.clearTyping(chatId: currentChatId, peerUserId: peerUser.id)
            }
        }
        .onChange(of: isInputFocused) { _, focused in
            if !focused { UserPresenceService.shared.clearTyping(chatId: currentChatId, peerUserId: peerUser.id) }
        }
        .onChange(of: searchState.query) { _, _ in
            guard isSearchingInChat else { return }
            scheduleInChatSearch()
        }
        .onChange(of: searchGeneration) { _, _ in
            guard isSearchingInChat else { return }
            scheduleInChatSearch(debounce: false)
        }
        .onDisappear {
            let anchor = scrollPosition.viewID(type: String.self) ?? viewport.target
            if viewport.followsLatest { UserDefaults.standard.removeObject(forKey: bookmarkKey) }
            else if let anchor { UserDefaults.standard.set(anchor, forKey: bookmarkKey) }
            visible = false
            searchTask?.cancel()
            searchTask = nil
            isSearchFocused = false
            cancelNavigation()
            repo.clearActiveChat(currentChatId)
            UserPresenceService.shared.clearTyping(chatId: currentChatId, peerUserId: peerUser.id)
            highlightResetTask?.cancel()
            highlightResetTask = nil
        }
        .fullWidthSwipeBack()
        .tint(Color.primary)
    }

    // MARK: - Context Menu Actions

    private func contextMenuActions(for message: ChatMessage, isFromMe: Bool) -> [MessageContextAction] {
        var list: [MessageContextAction] = [
            MessageContextAction(
                id: "reply",
                title: "Ответить",
                systemImage: "arrowshape.turn.up.left"
            ) {
                beginReply(to: message)
            },
            MessageContextAction(
                id: "forward",
                title: "Переслать",
                systemImage: "arrowshape.turn.up.right"
            ) {
                isInputFocused = false
                let author = isFromMe ? (AuthRepository.shared.currentUser?.displayTitle ?? "Вы") : peerUser.displayTitle
                activeSheet = .forward(.chatMessage(message: message, authorName: author))
            }
        ]

        if let text = message.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, message.type == .text {
            list.append(
                MessageContextAction(
                    id: "copy",
                    title: "Скопировать",
                    systemImage: "doc.on.doc"
                ) {
                    UIPasteboard.general.string = text
                    SlooshHaptics.copy()
                    ToastManager.shared.show(title: "Скопировано", icon: "doc.on.doc")
                }
            )
        }

        if isFromMe && message.type == .text && message.deliveryStatus != .sending && message.deliveryStatus != .failed && !isSavingEdit {
            list.append(
                MessageContextAction(
                    id: "edit",
                    title: "Редактировать",
                    systemImage: "pencil"
                ) {
                    if isSearchingInChat {
                        endInChatSearch()
                    }
                    withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82)) {
                        editingMessage = message
                        replyingMessage = nil
                        composer.edit = .init(text: message.text ?? "")
                    }
                    Task { @MainActor in
                        await Task.yield()
                        isInputFocused = true
                    }
                }
            )
        }

        let queued = repo.isMessageInOutbox(chatId: currentChatId, messageId: message.id)
        list.append(
            MessageContextAction(
                id: "delete",
                title: queued ? "Отменить отправку" : "Удалить у всех",
                systemImage: "trash",
                isDestructive: true
            ) {
                if queued {
                    if repo.cancelQueuedMessage(chatId: currentChatId, id: message.id) {
                        messages.removeAll { $0.id == message.id }
                    } else {
                        ToastManager.shared.show(title: "Не удалось отменить отправку", icon: "exclamationmark.circle")
                    }
                } else {
                    deleteMessage(message)
                }
            }
        )

        return list
    }

    private func beginReply(to msg: ChatMessage) {
        if isSearchingInChat {
            endInChatSearch()
        }
        withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82)) {
            replyingMessage = msg
            composer.edit = nil
            editingMessage = nil
        }
        Task { @MainActor in
            await Task.yield()
            isInputFocused = true
        }
    }

    private func triggerHighlight(for messageId: String) {
        highlightResetTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            highlightedMessageId = messageId
        }
        highlightResetTask = Task {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.35)) {
                    if highlightedMessageId == messageId {
                        highlightedMessageId = nil
                    }
                }
            }
        }
    }

    // MARK: - Message List (Minute-Grouping + Calendar Date Pills + Swipe-to-Reply)

    private enum ChatSpace: Hashable { case viewport }

    private var messageList: some View {
        GeometryReader { bounds in
            let visibleBottom = ChatComposerLayout.visibleBottom(height: bounds.size.height, barHeight: composerHeight)
            let canMeasureEnd = didRestore && !messages.isEmpty
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    messageRows
                        .scrollTargetLayout()
                        .padding(.vertical, 8)
                        .onGeometryChange(for: ChatEndPosition.self) { content in
                            guard canMeasureEnd else { return .pending }
                            let bottom = content.frame(in: .named(ChatSpace.viewport)).maxY
                            return ChatEndPosition(distance: bottom - visibleBottom)
                        } action: { position in
                            guard position != .pending else { return }
                            viewport.updateEndVisibility(position != .history && history.upper == nil)
                            if history.upper == nil, let lastID = messages.last?.id,
                               viewport.needsOpeningCorrection(position, hasMessages: true) {
                                if position == .gap {
                                    scrollPosition.scrollTo(id: lastID, anchor: .bottom)
                                } else {
                                    // Include the stack's trailing padding once the card has a measured height.
                                    scrollToLatest(animated: false)
                                }
                            }
                            if viewport.isNearEnd { markVisibleChatRead() }
                        }
                }
                .scrollPosition($scrollPosition, anchor: .top)
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.bottom, for: .alignment)
                .defaultScrollAnchor(viewport.followsLatest ? .bottom : .top, for: .sizeChanges)
                .scrollDismissesKeyboard(.interactively)
                .scrollEdgeEffectStyle(.soft, for: .all)
                .historyPaging(scrolling: scrollingHistory, overflows: $timelineOverflows, load: loadPage)
                .onScrollPhaseChange { _, phase in
                    scrollingHistory = phase == .interacting || phase == .decelerating
                    switch phase {
                    case .tracking:
                        manualScrollGeneration &+= 1
                        pageFailed = false
                        navigationTask?.cancel()
                        navigationTask = nil
                        viewport.cancelJump()
                        viewport.finishOpening()
                    case .interacting, .decelerating: viewport.beginNavigation()
                    case .idle: viewport.endNavigation()
                    default: break
                    }
                }
                .onChange(of: messages.last?.id) { previous, latest in
                    if let expandedTail {
                        self.expandedTail = nil
                        if latest == expandedTail { return }
                    }
                    handleLastMessageChange(previous, latest)
                }
                .overlay {
                    if messages.isEmpty && (refreshFailed || connection.state == .offline) {
                        if connection.state == .offline {
                            Text("История загрузится, когда появится сеть.")
                                .foregroundStyle(.secondary)
                        } else {
                            Button("Загрузить историю ещё раз") { retryGeneration += 1 }
                                .buttonStyle(.glass)
                        }
                    }
                }

                if isSearchingInChat && searchState.isShowingResultsList && !searchState.hits.isEmpty {
                    ChatInlineSearchResultsOverlay(
                        state: searchState,
                        peerUser: peerUser,
                        currentUserId: currentUserId,
                        background: chatCanvasBackground,
                        onSelectHit: { hitId in
                            selectSearchHit(hitId)
                        },
                        onLoadMore: {
                            loadMoreSearchResults(autoAdvanceFrom: nil)
                        },
                        onRetry: {
                            retryInChatSearch()
                        }
                    )
                    .transition(.opacity)
                }
            }
            // Only the composer owns the inset. iOS fades the scroll edge as
            // rows pass behind it. The floating arrow never grows that inset.
            .safeAreaBar(edge: .bottom, spacing: 0) {
                Group {
                    if isSearchingInChat {
                        ChatInlineSearchFooter(
                            state: searchState,
                            isSearchFocused: isSearchFocused,
                            onToggleResultsList: {
                                SlooshHaptics.selection()
                                withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
                                    searchState.isShowingResultsList.toggle()
                                }
                                if searchState.isShowingResultsList {
                                    isSearchFocused = false
                                }
                            },
                            onStepOlder: {
                                stepSearchOlder()
                            },
                            onStepNewer: {
                                stepSearchNewer()
                            },
                            onRetry: {
                                retryInChatSearch()
                            }
                        )
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    } else {
                        inputBar
                            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    composerHeight = height
                }
            }
            .coordinateSpace(name: ChatSpace.viewport)
            .safeAreaBar(edge: .top, spacing: 0) {
                if isSearchingInChat {
                    ChatInlineSearchBar(
                        query: $searchState.query,
                        isBusy: searchState.isSearching || searchState.isLoadingMore,
                        isFocused: $isSearchFocused,
                        onSubmit: {
                            handleSearchSubmit()
                        },
                        onClear: {
                            clearInChatSearchQuery()
                        },
                        onCancel: {
                            endInChatSearch()
                        }
                    )
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
            }

            // Use the reader's coordinates outside both safe-area bars. The
            // button and its hit target end above the measured composer.
            if !isSearchingInChat, let buttonBottom = ChatComposerLayout.latestButtonBottom(visibleBottom: visibleBottom) {
                latestButtonOverlay
                    .frame(width: bounds.size.width, height: buttonBottom, alignment: .bottomTrailing)
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: isSearchingInChat)
    }

    private var latestButtonOverlay: some View {
        let show = !messages.isEmpty && viewport.showsLatestButton(
            overflows: timelineOverflows, hasLaterPage: history.upper != nil
        )
        let hudAnimation: Animation = show
            ? .spring(duration: 0.38, bounce: 0.08)
            : .easeOut(duration: 0.26)
        return latestButton
            .opacity(show ? 1 : 0)
            .blur(radius: show || reduceMotion ? 0 : 14)
            .animation(reduceMotion ? .easeOut(duration: 0.14) : hudAnimation, value: show)
            .allowsHitTesting(show)
            .accessibilityHidden(!show)
    }

    private var latestButton: some View {
        let badgeText = MessengerTimelineViewport.badgeText(for: viewport.newMessagesCount)
        return Button {
            manualScrollGeneration &+= 1
            cancelNavigation()
            let generation = manualScrollGeneration
            if history.upper != nil {
                history = HistoryWindow()
                syncMessages(remoteList: repo.loadMessagesFromDisk(chatId: currentChatId))
            }
            // Keep the loaded rows stable during deceleration. Only geometry
            // confirms arrival and clears the badge.
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.26), completionCriteria: .removed) {
                scrollPosition.scrollTo(edge: .bottom)
            } completion: {
                guard generation == manualScrollGeneration, viewport.target == nil,
                      !viewport.isNearEnd, history.upper == nil, let lastID = messages.last?.id else { return }
                // A flick can interrupt the edge animation. Resolve against the
                // measured row once, unless a newer gesture took over.
                scrollPosition.scrollTo(id: lastID, anchor: .bottom)
            }
        } label: {
            Image(systemName: "arrow.down").font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .glassForeground()
                .frame(width: ChatComposerLayout.controlSize, height: ChatComposerLayout.controlSize)
                .glassEffect(.regular.interactive(), in: Circle())
                .padding(ChatComposerLayout.arrowHitSlop)
                .contentShape(Rectangle())
        }
        .buttonStyle(.glassPress)
        .overlay(alignment: .top) {
            if let badgeText {
                Text(badgeText)
                    .font(.system(size: 11, weight: .bold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(Color(UIColor.systemBackground))
                    .padding(.horizontal, badgeText.count > 1 ? 6 : 5)
                    .frame(minWidth: 20, minHeight: 20)
                    .background(Capsule().fill(Color.primary))
                    .offset(y: ChatComposerLayout.arrowHitSlop - 10)
                    .allowsHitTesting(false)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .accessibilityLabel(
            viewport.newMessagesCount > 0
                ? "К новым сообщениям: \(viewport.newMessagesCount)"
                : "К последнему сообщению"
        )
        .padding(.top, 10 - ChatComposerLayout.arrowHitSlop)
        .padding(.horizontal, ChatComposerLayout.horizontalMargin(focused: isInputFocused) - ChatComposerLayout.arrowHitSlop)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: isInputFocused)
        .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.2), value: viewport.newMessagesCount)
    }

    private func handleLastMessageChange(_ previous: String?, _ latest: String?) {
        guard latest != nil, let last = messages.last else { return }
        guard viewport.target == nil, history.upper == nil else { return }
        if let previous, timeline.byId[previous] == nil { return } // deletion
        let appendedIncomingCount: Int
        if let previous, let previousIndex = messages.lastIndex(where: { $0.id == previous }), previousIndex + 1 < messages.count {
            appendedIncomingCount = messages[(previousIndex + 1)...].filter { $0.senderId != currentUserId }.count
        } else {
            appendedIncomingCount = last.senderId == currentUserId ? 0 : 1
        }
        if viewport.shouldRevealAppend(
            outgoing: last.senderId == currentUserId && appendedIncomingCount == 0,
            initial: previous == nil,
            count: appendedIncomingCount
        ) {
            scrollToLatest(animated: true)
        }
    }

    private func scrollToLatest(animated: Bool) {
        // An edge remains valid while the lazy stack measures additional rows.
        withAnimation(animated && !reduceMotion ? .smooth(duration: 0.23) : nil) {
            scrollPosition.scrollTo(edge: .bottom)
        }
    }

    private func cancelNavigation() {
        navigationTask?.cancel()
        navigationTask = nil
        pageTask?.cancel()
        pageTask = nil
        scrollingHistory = false
        pageFailed = false
        viewport.cancelJump()
    }

    private func loadPage(earlier: Bool) {
        guard pageTask == nil, !pageFailed, viewport.target == nil,
              let query = history.request(earlier: earlier) else { return }
        let destination = currentChatId
        pageTask = Task {
            defer { if !Task.isCancelled { pageTask = nil } }
            let page = await repo.messagePage(chatId: destination, query: query)
            guard !Task.isCancelled, destination == currentChatId,
                  query == history.request(earlier: earlier) else { return }
            guard let page else {
                pageFailed = true
                ToastManager.shared.show(title: connection.state == .offline ? "Нет сети" : "История недоступна", icon: "exclamationmark.circle")
                return
            }
            let previous = messages.last?.id
            history.expand(page.map(\.id), earlier: earlier)
            syncMessages(remoteList: repo.loadMessagesFromDisk(chatId: destination))
            if !earlier && previous != messages.last?.id { expandedTail = messages.last?.id }
        }
    }

    private func revealQuote(_ id: String, persistentHighlight: Bool = false) {
        cancelNavigation()
        let destination = currentChatId
        navigationTask = Task {
            if timeline.byId[id] == nil {
                let cached = repo.loadMessagesFromDisk(chatId: destination)
                if connection.state != .offline || !cached.contains(where: { $0.id == id }) {
                    guard connection.state != .offline else {
                        ToastManager.shared.show(title: "Нет сети", icon: "wifi.slash")
                        return
                    }
                    guard let left = await repo.messagePage(chatId: destination, query: .before(id)),
                          !Task.isCancelled else {
                        if !Task.isCancelled { ToastManager.shared.show(title: "Не удалось загрузить оригинал", icon: "wifi.exclamationmark") }
                        return
                    }
                    guard left.contains(where: { $0.id == id }) else {
                        ToastManager.shared.show(title: "Оригинал недоступен", icon: "exclamationmark.circle")
                        return
                    }
                    _ = await repo.messagePage(chatId: destination, query: .after(id))
                }
                guard !Task.isCancelled, currentChatId == destination else { return }
                let rows = repo.loadMessagesFromDisk(chatId: destination)
                guard let range = HistoryWindow.around(id, in: rows) else {
                    ToastManager.shared.show(title: "Оригинал недоступен", icon: "exclamationmark.circle")
                    return
                }
                viewport.beginJump(id)
                history = range
                syncMessages(remoteList: rows)
                await Task.yield()
            } else { viewport.beginJump(id) }
            guard !Task.isCancelled, timeline.byId[id] != nil else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.32)) {
                scrollPosition.scrollTo(id: id, anchor: .center)
            }
            if persistentHighlight {
                highlightResetTask?.cancel()
                highlightResetTask = nil
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    highlightedMessageId = id
                }
            } else {
                triggerHighlight(for: id)
            }
        }
    }

    // MARK: - Inline Telegram-Style In-Chat Search

    private func beginInChatSearch() {
        SlooshHaptics.selection()
        cancelNavigation()
        searchTask?.cancel()
        searchTask = nil
        lastSearchedTerm = ""
        isInputFocused = false
        searchState = InChatSearchState()
        withAnimation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.12)) {
            isSearchingInChat = true
        }
    }

    private func endInChatSearch() {
        navigationTask?.cancel()
        navigationTask = nil
        viewport.cancelJump()
        searchTask?.cancel()
        searchTask = nil
        let searchHighlightId = searchState.activeHit?.id
        isSearchFocused = false
        lastSearchedTerm = ""
        withAnimation(reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.08)) {
            isSearchingInChat = false
            searchState = InChatSearchState()
        }
        if let searchHighlightId, highlightedMessageId == searchHighlightId {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                highlightedMessageId = nil
            }
        }
    }

    private func clearInChatSearchQuery() {
        navigationTask?.cancel()
        navigationTask = nil
        viewport.cancelJump()
        searchTask?.cancel()
        searchTask = nil
        let searchHighlightId = searchState.activeHit?.id
        lastSearchedTerm = ""
        searchState = InChatSearchState()
        if let searchHighlightId, highlightedMessageId == searchHighlightId {
            highlightedMessageId = nil
        }
        isSearchFocused = true
    }

    private func handleSearchSubmit() {
        let term = searchState.term
        guard !term.isEmpty else {
            isSearchFocused = false
            return
        }
        if lastSearchedTerm != term {
            scheduleInChatSearch(debounce: false)
        } else if !searchState.hits.isEmpty {
            isSearchFocused = false
        }
    }

    private func retryInChatSearch() {
        if searchState.cursor != nil && !searchState.hits.isEmpty {
            loadMoreSearchResults(autoAdvanceFrom: nil)
        } else {
            searchGeneration += 1
        }
    }

    private func scheduleInChatSearch(debounce: Bool = true) {
        navigationTask?.cancel()
        navigationTask = nil
        viewport.cancelJump()
        searchTask?.cancel()
        let term = searchState.term
        guard !term.isEmpty else {
            let oldHighlight = searchState.activeHit?.id
            lastSearchedTerm = ""
            searchState.resetForNewTerm()
            if let oldHighlight, highlightedMessageId == oldHighlight {
                highlightedMessageId = nil
            }
            return
        }

        if lastSearchedTerm != term {
            let oldHighlight = searchState.activeHit?.id
            lastSearchedTerm = term
            searchState.resetForNewTerm()
            if let oldHighlight, highlightedMessageId == oldHighlight {
                highlightedMessageId = nil
            }
        } else {
            searchState.failed = false
            searchState.isSearching = true
        }

        let destination = currentChatId
        let owner = currentUserId
        let scrollGeneration = manualScrollGeneration
        searchTask = Task {
            if debounce {
                do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            }
            guard !Task.isCancelled, isSearchingInChat, destination == currentChatId,
                  owner == currentUserId, searchState.term == term else { return }

            let offline = connection.state == .offline
            let diskRows = repo.loadMessagesFromDisk(chatId: destination)
            let localHits = makeSearchHits(from: diskRows, matching: term)
            let prevActiveId = searchState.activeHit?.id

            if offline {
                searchState.applyBatch(localHits, nextCursor: nil, failed: false, isOffline: true, finished: true)
                searchState.isSearching = false
                if scrollGeneration == manualScrollGeneration, let activeId = searchState.activeHit?.id, activeId != prevActiveId {
                    revealQuote(activeId, persistentHighlight: true)
                }
                return
            }

            // Show cached hits right away while remote history pages scan.
            if !localHits.isEmpty {
                searchState.applyBatch(localHits, nextCursor: nil, failed: false, isOffline: false, finished: false)
                if scrollGeneration == manualScrollGeneration, let activeId = searchState.activeHit?.id, activeId != prevActiveId {
                    revealQuote(activeId, persistentHighlight: true)
                }
            }

            let pendingOnly = makeSearchHits(
                from: diskRows.filter { $0.deliveryStatus == .sending || $0.deliveryStatus == .failed },
                matching: term
            )
            var collected = pendingOnly
            var seen = Set(collected.map(\.id))
            var cursor: String? = nil
            var pagesScanned = 0

            repeat {
                let query = cursor.map(HistoryQuery.before) ?? .latest
                let page = await repo.messagePage(chatId: destination, query: query, cache: false)
                guard !Task.isCancelled, isSearchingInChat, destination == currentChatId,
                      owner == currentUserId, searchState.term == term else { return }
                guard let page else {
                    searchState.applyBatch(collected, nextCursor: cursor, failed: true, isOffline: connection.state == .offline, finished: false)
                    searchState.isSearching = false
                    return
                }
                pagesScanned += 1
                let pageHits = makeSearchHits(from: page, matching: term)
                for hit in pageHits where seen.insert(hit.id).inserted {
                    collected.append(hit)
                }
                let next = page.first?.id
                let full = page.count >= HistoryQuery.size + (cursor == nil ? 0 : 1)
                cursor = full && next != cursor ? next : nil
            } while cursor != nil && collected.count < ChatSearchMatcher.pageMatchBatch && pagesScanned < ChatSearchMatcher.maxPagesPerStep

            // Remote scan is authoritative for keys >= cursor; keep queued outbox rows and strictly older cached rows.
            let olderCached = cursor.map { edge in localHits.filter { $0.id < edge } } ?? []
            let finalHits = ChatSearchMatcher.merge(olderCached, adding: collected)
            let beforeActive = searchState.activeHit?.id
            searchState.applyBatch(finalHits, nextCursor: cursor, failed: false, isOffline: false, finished: true, replacing: true)
            searchState.isSearching = false

            if scrollGeneration == manualScrollGeneration, let activeId = searchState.activeHit?.id, activeId != beforeActive {
                revealQuote(activeId, persistentHighlight: true)
            }
        }
    }

    private func loadMoreSearchResults(autoAdvanceFrom previousActiveId: String?) {
        guard !searchState.isLoadingMore, let startCursor = searchState.cursor else { return }
        let term = searchState.term
        guard !term.isEmpty else { return }
        guard connection.state != .offline else {
            searchState.isOffline = true
            ToastManager.shared.show(title: "Нет сети", icon: "wifi.slash")
            return
        }

        let destination = currentChatId
        let owner = currentUserId
        searchState.isLoadingMore = true
        searchState.failed = false

        searchTask?.cancel()
        let scrollGeneration = manualScrollGeneration
        searchTask = Task {
            defer {
                if isSearchingInChat && searchState.term == term {
                    searchState.isLoadingMore = false
                }
            }
            var cursor: String? = startCursor
            var newlyFound: [ChatSearchHit] = []
            var seen = Set(searchState.hits.map(\.id))
            var pagesScanned = 0

            repeat {
                guard let currentCursor = cursor else { break }
                let page = await repo.messagePage(chatId: destination, query: .before(currentCursor), cache: false)
                guard !Task.isCancelled, isSearchingInChat, destination == currentChatId,
                      owner == currentUserId, searchState.term == term else { return }
                guard let page else {
                    searchState.cursor = cursor
                    searchState.failed = true
                    return
                }
                pagesScanned += 1
                let pageHits = makeSearchHits(from: page, matching: term)
                for hit in pageHits where seen.insert(hit.id).inserted {
                    newlyFound.append(hit)
                }
                let next = page.first?.id
                let full = page.count >= HistoryQuery.size + 1
                cursor = full && next != currentCursor ? next : nil
            } while cursor != nil && newlyFound.count < ChatSearchMatcher.pageMatchBatch && pagesScanned < ChatSearchMatcher.maxPagesPerStep

            searchState.applyBatch(newlyFound, nextCursor: cursor, failed: false, isOffline: false, finished: true)

            if scrollGeneration == manualScrollGeneration, let previousActiveId, searchState.activeHit?.id == previousActiveId {
                if let hit = searchState.stepOlder(), hit.id != previousActiveId {
                    revealQuote(hit.id, persistentHighlight: true)
                } else if cursor == nil {
                    ToastManager.shared.show(title: "Больше совпадений нет", icon: "magnifyingglass")
                } else {
                    ToastManager.shared.show(title: "Пока не найдено · Нажмите ↑ ещё раз", icon: "magnifyingglass")
                }
            }
        }
    }

    private func stepSearchOlder() {
        SlooshHaptics.selection()
        if let hit = searchState.stepOlder() {
            revealQuote(hit.id, persistentHighlight: true)
        } else if searchState.cursor != nil {
            loadMoreSearchResults(autoAdvanceFrom: searchState.activeHit?.id)
        }
    }

    private func stepSearchNewer() {
        guard let hit = searchState.stepNewer() else { return }
        SlooshHaptics.selection()
        revealQuote(hit.id, persistentHighlight: true)
    }

    private func selectSearchHit(_ hitId: String) {
        SlooshHaptics.selection()
        isSearchFocused = false
        var selected: ChatSearchHit?
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
            selected = searchState.select(hitId: hitId)
        }
        if let selected {
            revealQuote(selected.id, persistentHighlight: true)
        }
    }

    private func makeSearchHits(from rows: [ChatMessage], matching term: String) -> [ChatSearchHit] {
        rows.compactMap { row in
            let text = ChatSearchMatcher.searchableText(
                text: row.text,
                mediaTitle: row.media?.title,
                watchPartyTitle: row.watchParty?.title
            )
            guard !text.isEmpty, ChatSearchMatcher.matches(text, query: term) else { return nil }
            let hasBodyText = row.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            return ChatSearchHit(
                id: row.id,
                senderId: row.senderId,
                timestampMs: row.timestampMs,
                text: text,
                isMediaOnly: !hasBodyText && (row.media != nil || row.watchParty != nil)
            )
        }
    }

    private var messageRows: some View {
        let stubs = timeline.stubs
        let byId = timeline.byId
        return LazyVStack(spacing: 0) {
            ForEach(messages.enumerated(), id: \.element.id) { index, message in
                let isFromMe = message.senderId == currentUserId
                let showMeta = MessengerGroupingPolicy.shouldShowMeta(at: index, in: stubs)
                let showDate = MessengerGroupingPolicy.shouldShowDateSeparator(at: index, in: stubs)

                VStack(spacing: 0) {
                    if showDate {
                        dateSeparatorPill(timestampMs: message.timestampMs)
                    }

                    PeakMessageBubbleView(
                        message: message,
                        peerUser: peerUser,
                        isFromMe: isFromMe,
                        showMeta: showMeta,
                        repliedMessage: message.replyToId.flatMap { byId[$0] },
                        myCurrentReaction: message.reactions?[currentUserId],
                        contextActions: contextMenuActions(for: message, isFromMe: isFromMe),
                        isHighlighted: highlightedMessageId == message.id,
                        searchHighlightQuery: (isSearchingInChat && !searchState.term.isEmpty) ? searchState.term : nil,
                        isSearchActiveMatch: isSearchingInChat && searchState.activeHit?.id == message.id,
                        onOpenMovie: { movieId in
                            selectedMovieIdForDetails = movieId
                        },
                        onPlayDirectly: { media in
                            if media.isClip && !MomentsFeature.isEnabled {
                                MomentsFeature.showUnavailable()
                            } else if media.isClip, let clip = media.toMovieClip() {
                                selectedClipForPlayback = clip
                            } else {
                                activeSheet = .directPlay(media)
                            }
                        },
                        onJumpToMessage: { targetId in
                            SlooshHaptics.selection()
                            revealQuote(targetId)
                        },
                        onReact: { emoji, msg in
                            addReaction(emoji, to: msg)
                        },
                        onRetry: { msg in
                            retryMessage(msg)
                        }
                    )
                    .messageSwipeToReply {
                        beginReply(to: message)
                    }
                }
                .id(message.id)
                .transition(reduceMotion ? AnyTransition.opacity : .asymmetric(
                    insertion: .scale(scale: 0.96, anchor: isFromMe ? .bottomTrailing : .bottomLeading)
                        .combined(with: .opacity),
                    removal: .opacity
                ))
            }
        }
    }

    private func dateSeparatorPill(timestampMs: Int64) -> some View {
        Text(MessengerGroupingPolicy.formatDateHeader(timestampMs: timestampMs))
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .glassEffect(.regular, in: Capsule())
            .padding(.top, 12)
            .padding(.bottom, 8)
    }

    // MARK: - Animated Telegram Style Input Bar (iOS 26+ Liquid Glass)

    private var trimmedText: String { messageText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasTextToSending: Bool { !trimmedText.isEmpty }

    private var isExpandedInput: Bool { replyingMessage != nil || editingMessage != nil }

    private func replyHeaderTitle(for msg: ChatMessage) -> String {
        if msg.senderId == peerUser.id {
            return "В ответ \(peerUser.displayTitle)"
        } else {
            return "В ответ себе"
        }
    }

    private func replyPreviewText(for msg: ChatMessage) -> String {
        if let text = msg.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        if msg.type == .media, let media = msg.media {
            return media.title
        }
        if msg.type == .watchParty, let party = msg.watchParty {
            return "Совместный просмотр: \(party.title)"
        }
        return "Медиа"
    }

    private var attachmentAndTextField: some View {
        HStack(alignment: .bottom, spacing: 8) {
            // Attach Movie / Shared Picker Menu
            if editingMessage == nil {
                Menu {
                    Button {
                        isInputFocused = false
                        SlooshHaptics.selection()
                        activeSheet = .movieSelector
                    } label: {
                        Label("Прикрепить фильм", systemImage: "film")
                    }

                    Button {
                        isInputFocused = false
                        SlooshHaptics.action()
                        WatchPartyRepository.shared.openNewSwipeRoom(with: peerUser)
                    } label: {
                        Label("Выбрать фильм вдвоём", systemImage: "sparkles.tv")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 21, weight: .medium))
                        .foregroundStyle(.primary)
                        .glassForeground()
                        .frame(width: ChatComposerLayout.controlSize, height: ChatComposerLayout.controlSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.glassPress)
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectID("attachment", in: composerGlass)
                .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
                .accessibilityLabel("Прикрепить фильм или выбрать вдвоём")
            }

            // The text row and both buttons share a baseline when the preview grows.
            VStack(alignment: .leading, spacing: 0) {
                // 1. Inline Reply Preview
                if let replying = replyingMessage {
                    HStack(spacing: 8) {
                        Capsule()
                            .fill(colorScheme == .dark ? Color.white : Color.black)
                            .frame(width: 2.5, height: 36)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(replyHeaderTitle(for: replying))
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(colorScheme == .dark ? .white : .primary)
                                .lineLimit(1)

                            Text(replyPreviewText(for: replying))
                                .font(.system(size: 13.5, weight: .regular))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        Button {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82)) {
                                replyingMessage = nil
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 10)
                    .padding(.bottom, 2)
                    .transition(reduceMotion ? AnyTransition.opacity : .asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .bottom)),
                        removal: .opacity.combined(with: .move(edge: .bottom))
                    ))
                }
                // 2. Inline Edit Preview
                else if let editing = editingMessage {
                    HStack(spacing: 8) {
                        Capsule()
                            .fill(colorScheme == .dark ? Color.white : Color.black)
                            .frame(width: 2.5, height: 36)

                        VStack(alignment: .leading, spacing: 3) {
                            Text("Редактирование")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(colorScheme == .dark ? .white : .primary)
                                .lineLimit(1)

                            Text(editing.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? (editing.text ?? "") : "Сообщение")
                                .font(.system(size: 13.5, weight: .regular))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        Button {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82)) {
                                editingMessage = nil
                                composer.edit = nil
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 10)
                    .padding(.bottom, 2)
                    .transition(reduceMotion ? AnyTransition.opacity : .asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .bottom)),
                        removal: .opacity.combined(with: .move(edge: .bottom))
                    ))
                }

                // 3. Text Input Field
                TextField("Сообщение", text: $composer.value.text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 17))
                    .foregroundColor(.primary)
                    .tint(colorScheme == .dark ? Color.white : Color.black)
                    .lineLimit(1...6)
                    .focused($isInputFocused)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, minHeight: ChatComposerLayout.controlSize, alignment: .leading)
                    .disabled(isSavingEdit)
                if trimmedText.utf16.count > MessengerTimelinePolicy.maxTextLength {
                    Text("Слишком длинное сообщение · до 4 000 знаков")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 10)
                }
            }
            .padding(.horizontal, 14)
            .glassEffect(
                .regular.interactive(),
                in: RoundedRectangle(cornerRadius: ChatComposerLayout.controlSize / 2, style: .continuous)
            )
            .glassEffectID("textField", in: composerGlass)
        }
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            GlassEffectContainer(spacing: 8) {
                attachmentAndTextField
            }

            // Telegram-style Animated Sliding/Popping Send Button
            if hasTextToSending {
                Button {
                    sendMessage()
                } label: {
                    Image(systemName: editingMessage != nil ? "checkmark" : "arrow.up")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(colorScheme == .dark ? .black : .white)
                        .glassForeground(isInverted: true)
                        .frame(width: ChatComposerLayout.controlSize, height: ChatComposerLayout.controlSize)
                        .background(
                            Circle()
                                .fill(colorScheme == .dark ? Color.white : Color.black)
                        )
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .buttonStyle(.glassPress)
                .transition(
                    reduceMotion ? AnyTransition.opacity : .asymmetric(
                        insertion: .scale(scale: 0.3).combined(with: .opacity).combined(with: .move(edge: .trailing)),
                        removal: .scale(scale: 0.3).combined(with: .opacity).combined(with: .move(edge: .trailing))
                    )
                )
                .disabled(isSavingEdit || !MessengerTimelinePolicy.canSend(messageText))
                .accessibilityLabel(editingMessage == nil ? "Отправить" : "Сохранить")
            }
        }
        .padding(.top, ChatComposerLayout.topSpacing)
        .padding(.horizontal, ChatComposerLayout.horizontalMargin(focused: isInputFocused))
        .padding(.bottom, ChatComposerLayout.bottomMargin(focused: isInputFocused))
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: isInputFocused)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: hasTextToSending)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: isExpandedInput)
    }

    // MARK: - Actions & Logic

    private func syncMessages(remoteList: [ChatMessage]) {
        let uid = currentUserId
        if viewport.followsLatest && history.upper == nil && messages.count < HistoryQuery.size && !history.exhausted {
            history.lower = nil
        }
        let filteredRemote = history.select(remoteList)
        var mergedRemote: [ChatMessage] = []
        for remoteMsg in filteredRemote {
            var msg = remoteMsg
            if msg.deliveryStatus == nil { msg.deliveryStatus = .sent }

            if let override = pendingReactionOverrides[msg.id] {
                var reactions = msg.reactions ?? [:]
                reactions[uid] = override.isEmpty ? nil : override
                msg.reactions = reactions
            }
            mergedRemote.append(msg)
        }

        if mergedRemote != messages { messages = mergedRemote }
        markVisibleChatRead()
    }

    private func observeConversation(_ current: ChatSession) async {
        var lastOutcome: Bool?
        while !Task.isCancelled && session == current {
            var recent: [String] = []
            let success = await repo.refreshMessages(chatId: current.chatId) { recent = $0 }
            guard !Task.isCancelled, session == current else { return }
            if lastOutcome != success {
                AppDiagnostics.shared.log("[Messenger] history success=\(success) transport=\(current.connection)")
                lastOutcome = success
            }
            refreshFailed = !success
            if success {
                syncMessages(remoteList: repo.loadMessagesFromDisk(chatId: current.chatId))
                history.confirmLatest(recent)
            }

            if success && current.connection == .live { return }
            let base = NetworkMonitor.shared.adaptivePolicy.messengerPollIntervalSeconds
            let seconds = max(1.6, min(6, base))
            try? await Task.sleep(for: .seconds(seconds))
        }
    }

    // A slow presence endpoint must never block the next history request.
    private func observePeer(_ current: ChatSession) async {
        while !Task.isCancelled && session == current {
            _ = await UserPresenceService.shared.fetchUserPresence(userId: peerUser.id)
            try? await Task.sleep(for: .seconds(current.connection == .live ? 25 : 15))
        }
    }

    private func markVisibleChatRead() {
        guard session.active && viewport.followsLatest && viewport.isNearEnd && history.upper == nil else { return }
        repo.markMessagesAsRead(chatId: currentChatId, peerUserId: peerUser.id, displayed: Set(messages.map(\.id)))
    }

    private func sendMediaCard(_ media: MediaCardPayload) {
        let uid = currentUserId
        guard !uid.isEmpty, uid == composer.owner else { return }
        let replyId = replyingMessage?.id
        let highestKnownTs = messages.last?.timestampMs ?? 0
        let monotonicTs = repo.generateMonotonicTimestamp(after: highestKnownTs)
        let msgId = "msg_\(monotonicTs)_\(UUID().uuidString.prefix(8).lowercased())"

        SlooshHaptics.send()

        let optimisticMessage = ChatMessage(
            id: msgId,
            senderId: uid,
            receiverId: peerUser.id,
            type: .media,
            text: trimmedText.isEmpty ? nil : trimmedText,
            media: media,
            timestampMs: monotonicTs,
            replyToId: replyId,
            isRead: false,
            deliveryStatus: .sending
        )

        guard repo.sendMessage(toPeerUser: peerUser, message: optimisticMessage) else {
            ToastManager.shared.show(title: "Не удалось добавить в очередь", icon: "exclamationmark.circle")
            return
        }
        messageText = ""
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.23)) {
            replyingMessage = nil
            if history.upper == nil { self.messages.append(optimisticMessage) }
            else { viewport.noteNewMessages() }
        }

    }

    private func sendMessage() {
        let trimmed = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MessengerTimelinePolicy.canSend(trimmed), !currentUserId.isEmpty, currentUserId == composer.owner else { return }

        let chatId = currentChatId
        UserPresenceService.shared.clearTyping(chatId: chatId, peerUserId: peerUser.id)

        SlooshHaptics.send()

        if var editing = editingMessage {
            guard !isSavingEdit else { return }
            isSavingEdit = true
            editing.text = trimmed
            editing.isEdited = true
            Task {
                let saved = await repo.editMessage(chatId: chatId, message: editing, peerUser: peerUser)
                isSavingEdit = false
                guard chatId == currentChatId else { return }
                if saved {
                    if editingMessage?.id == editing.id && trimmedText == trimmed {
                        editingMessage = nil
                        composer.edit = nil
                    }
                    syncMessages(remoteList: repo.loadMessagesFromDisk(chatId: chatId))
                } else {
                    ToastManager.shared.show(title: "Не удалось сохранить изменения", icon: "exclamationmark.circle")
                }
            }
            return
        }

        let replyId = replyingMessage?.id
        let uid = currentUserId
        let highestKnownTs = messages.last?.timestampMs ?? 0
        let monotonicTs = repo.generateMonotonicTimestamp(after: highestKnownTs)
        let msgId = "msg_\(monotonicTs)_\(UUID().uuidString.prefix(8).lowercased())"

        // Оптимистичное создание сообщения за 0мс с единым стабильным ID и строго монотонным временем!
        let optimisticMessage = ChatMessage(
            id: msgId,
            senderId: uid,
            receiverId: peerUser.id,
            type: .text,
            text: trimmed,
            timestampMs: monotonicTs,
            replyToId: replyId,
            isRead: false,
            deliveryStatus: .sending
        )

        guard repo.sendMessage(toPeerUser: peerUser, message: optimisticMessage) else {
            ToastManager.shared.show(title: "Не удалось добавить в очередь", icon: "exclamationmark.circle")
            return
        }
        messageText = ""

        // Добавляем на UI мгновенно с плавной нативной пружиной
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.23)) {
            replyingMessage = nil
            editingMessage = nil
            if history.upper == nil { self.messages.append(optimisticMessage) }
            else { viewport.noteNewMessages() }
        }

    }

    private func retryMessage(_ msg: ChatMessage) {
        let chatId = currentChatId
        guard let index = messages.firstIndex(where: { $0.id == msg.id }),
              messages[index].deliveryStatus == .failed else { return }
        messages[index].deliveryStatus = .sending
        Task { await repo.retrySendMessage(chatId: chatId, messageId: msg.id, peerUser: peerUser) }
    }

    private func addReaction(_ emoji: String, to msg: ChatMessage) {
        let myId = currentUserId
        guard !myId.isEmpty else { return }
        SlooshHaptics.like()

        guard let i = messages.firstIndex(where: { $0.id == msg.id }) else { return }
        let updated = MessengerReactionPolicy.toggled(current: messages[i].reactions, userId: myId, emoji: emoji)
        let desired = updated?[myId]
        pendingReactionOverrides[msg.id] = desired ?? ""
        messages[i].reactions = updated
        let destination = currentChatId
        repo.setReaction(conversation: destination, id: msg.id, channel: false, desired: desired) { saved in
            pendingReactionOverrides[msg.id] = nil
            if !saved {
                syncMessages(remoteList: repo.loadMessagesFromDisk(chatId: destination))
                ToastManager.shared.show(title: "Реакция не сохранена", icon: "exclamationmark.circle")
            }
        }
    }

    private func deleteMessage(_ msg: ChatMessage) {
        let chatId = currentChatId
        Task {
            let removed = await repo.deleteMessage(chatId: chatId, messageId: msg.id, peerUser: peerUser)
            guard chatId == currentChatId else { return }
            guard removed else {
                ToastManager.shared.show(title: "Удаление не подтверждено", icon: "exclamationmark.circle")
                return
            }
            SlooshHaptics.destructive()
            messages.removeAll { $0.id == msg.id }
            if isSearchingInChat {
                searchState.removeHit(id: msg.id)
                if highlightedMessageId == msg.id {
                    highlightedMessageId = searchState.activeHit?.id
                    if let nextId = searchState.activeHit?.id {
                        revealQuote(nextId, persistentHighlight: true)
                    }
                }
            }
        }
    }

}

private struct ChatPeerAvatar: View {
    let peer: SlooshUser
    let connected: Bool
    @ObservedObject private var presence = UserPresenceService.shared

    var body: some View {
        let online = presence.getCachedPresence(userId: peer.id)?.isOnline ?? peer.isCurrentlyOnline
        SlooshAvatarView(avatarSource: peer.avatarUrl, fallbackText: peer.displayTitle,
                         size: 36, showOnline: true, isOnline: connected && online)
    }
}

private struct ChatPeerStatus: View {
    let peer: SlooshUser
    let chatId: String
    let connection: MessengerConnection
    let fallbackTyping: Bool
    let refreshFailed: Bool
    @ObservedObject private var presence = UserPresenceService.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let cached = presence.getCachedPresence(userId: peer.id)
        let online = cached?.isOnline ?? peer.isCurrentlyOnline
        let typing = presence.liveTypingState(chatId: chatId, peerUserId: peer.id) ?? fallbackTyping
        Group {
            if connection == .offline {
                MessengerConnectionLabel(state: connection)
            } else if typing {
                MessengerTypingLabel()
            } else if refreshFailed {
                Text("Не удалось обновить чат").foregroundStyle(.secondary)
            } else if connection == .reconnecting {
                MessengerConnectionLabel(state: connection)
            } else {
                Text(online ? "в сети" : PresenceFormatter.formatLastSeen(
                    isOnlineFlag: false, lastSeenMs: cached?.lastSeenMs ?? peer.lastSeenMs))
                    .foregroundStyle(online ? Color.primary : Color.secondary)
                    .contentTransition(.opacity)
            }
        }
        .font(.system(size: 12, weight: .medium))
        .lineLimit(1)
        .frame(minHeight: 16)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: typing)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: connection)
    }
}

// MARK: - Adaptive High-Contrast Monochrome Messenger Theme Colors

private let outgoingBubbleColor = Color(UIColor { trait in
    trait.userInterfaceStyle == .dark
        ? UIColor(red: 0.25, green: 0.25, blue: 0.275, alpha: 1.0)
        : UIColor(red: 0.87, green: 0.87, blue: 0.90, alpha: 1.0)
})

private let incomingBubbleColor = Color(UIColor { trait in
    trait.userInterfaceStyle == .dark
        ? UIColor(red: 0.145, green: 0.145, blue: 0.16, alpha: 1.0)
        : UIColor.systemBackground
})

private let activeReactionBgColor = Color(UIColor { trait in
    trait.userInterfaceStyle == .dark
        ? UIColor(white: 0.34, alpha: 1.0)
        : UIColor(red: 0.86, green: 0.86, blue: 0.89, alpha: 1.0)
})

private let inactiveReactionBgColor = Color(UIColor { trait in
    trait.userInterfaceStyle == .dark
        ? UIColor(white: 0.17, alpha: 0.96)
        : UIColor.systemBackground
})

// MARK: - Reusable Bubble Content (Shared by Live Feed & Elevated Context Menu Preview)

private struct PeakMessageBubbleContent: View {
    let message: ChatMessage
    let peerUser: SlooshUser
    let isFromMe: Bool
    let repliedMessage: ChatMessage?
    let isHighlighted: Bool
    let isPreview: Bool
    var searchHighlightQuery: String? = nil
    var isSearchActiveMatch: Bool = false
    let onOpenMovie: (String) -> Void
    let onPlayDirectly: (MediaCardPayload) -> Void
    let onJumpToMessage: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var outgoingTextColor: Color {
        colorScheme == .dark ? .white : .primary
    }

    private var outgoingMetaColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.68) : .secondary
    }

    private var repliedAuthorTitle: String {
        guard let replied = repliedMessage else { return "Ответ" }
        if replied.senderId == peerUser.id {
            return peerUser.displayTitle
        } else {
            return "Вы"
        }
    }

    private func repliedPreviewText(_ replied: ChatMessage) -> String {
        if let text = replied.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        if replied.type == .media, let title = replied.media?.title {
            return title
        }
        if replied.type == .watchParty, let title = replied.watchParty?.title {
            return "Совместный просмотр: \(title)"
        }
        return "Медиа"
    }

    @ViewBuilder
    private var forwardedBadge: some View {
        if let forwardedFrom = message.forwardedFromName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !forwardedFrom.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: "arrowshape.turn.up.right.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text("Переслано от \(forwardedFrom)")
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundColor(isFromMe ? outgoingMetaColor : .secondary)
        }
    }

    @ViewBuilder
    private var quote: some View {
        // Replied Message Quote (tap jumps smoothly to original message)
        if let replyID = message.replyToId {
            VStack(alignment: .leading, spacing: 2) {
                Text(repliedAuthorTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(isFromMe ? outgoingTextColor : .primary)
                    .lineLimit(1)
                Text(verbatim: repliedMessage.map(repliedPreviewText) ?? "Перейти к оригиналу")
                    .font(.footnote)
                    .foregroundColor(isFromMe ? outgoingMetaColor : .secondary)
                    .lineLimit(2)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 10)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(colorScheme == .dark ? Color.white.opacity(0.85) : Color.black.opacity(0.75))
                    .frame(width: 2.5)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
            .accessibilityAddTraits(.isButton)
            .onTapGesture {
                guard !isPreview else { return }
                onJumpToMessage(replyID)
            }
        }
    }

    var body: some View {
        Group {
            if message.type == .watchParty, let party = message.watchParty {
                VStack(alignment: isFromMe ? .trailing : .leading, spacing: 4) {
                    forwardedBadge
                        .padding(.horizontal, 4)
                    quote

                    WatchPartyInviteCardView(payload: party, isFromMe: isFromMe) { invite in
                        guard !isPreview else { return }
                        if invite.isSwipeMode {
                            WatchPartyRepository.shared.pendingSwipeRoomPresentation = WatchPartySwipePresentation(
                                partyId: invite.partyId,
                                peerUser: peerUser
                            )
                        } else {
                            let cid = invite.chatId ?? MessengerRepository.shared.getOrCreateChatId(peerUserId: peerUser.id)
                            WatchPartyRepository.shared.acceptInviteFromChat(partyId: invite.partyId, chatId: cid)
                        }
                    }
                }
            } else if message.type == .media, let media = message.media {
                VStack(alignment: isFromMe ? .trailing : .leading, spacing: 4) {
                    forwardedBadge
                        .padding(.horizontal, 4)
                    quote

                    MediaMessageCardView(media: media, onOpenDetails: { movieId in
                        guard !isPreview else { return }
                        onOpenMovie(movieId)
                    }, onPlayDirectly: { payload in
                        guard !isPreview else { return }
                        onPlayDirectly(payload)
                    }, onOpenTierList: { tierId in
                        guard !isPreview else { return }
                        if let url = DeepLinkManager.makeTierURL(id: tierId) {
                            DeepLinkManager.shared.handleURL(url)
                        }
                    })
                    if let caption = message.text, !caption.isEmpty {
                        highlightedBodyText(caption)
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    forwardedBadge

                    quote

                    // Text content
                    if let text = message.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        highlightedBodyText(text)
                            .font(.body)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundColor(isFromMe ? outgoingTextColor : .primary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(isFromMe ? outgoingBubbleColor : incomingBubbleColor)
                )
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.primary.opacity(isHighlighted ? 0.55 : 0), lineWidth: 2)
        )
        .scaleEffect(isHighlighted && !reduceMotion ? 1.02 : 1.0)
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.28, bounce: 0.25), value: isHighlighted)
    }

    @ViewBuilder
    private func highlightedBodyText(_ text: String) -> some View {
        if let query = searchHighlightQuery, !query.isEmpty {
            Text(ChatSearchHighlight.attributed(
                text,
                query: query,
                isDark: colorScheme == .dark,
                isActiveMatch: isSearchActiveMatch
            ))
        } else {
            Text(verbatim: text)
        }
    }
}

// MARK: - Peak Message Bubble View (Native iOS 26 Context Menu + Palette Reactions + Meta)

private struct PeakMessageBubbleView: View {
    let message: ChatMessage
    let peerUser: SlooshUser
    let isFromMe: Bool
    let showMeta: Bool
    let repliedMessage: ChatMessage?
    let myCurrentReaction: String?
    let contextActions: [MessageContextAction]
    let isHighlighted: Bool
    var searchHighlightQuery: String? = nil
    var isSearchActiveMatch: Bool = false
    let onOpenMovie: (String) -> Void
    let onPlayDirectly: (MediaCardPayload) -> Void
    let onJumpToMessage: (String) -> Void
    let onReact: (String, ChatMessage) -> Void
    let onRetry: ((ChatMessage) -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    private var outgoingMetaColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.65) : .secondary
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var outgoingReadCheckmarkColor: Color {
        colorScheme == .dark ? .white : .primary
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if isFromMe { Spacer(minLength: 56) }

            VStack(alignment: isFromMe ? .trailing : .leading, spacing: 5) {
                ZStack(alignment: isFromMe ? .bottomTrailing : .bottomLeading) {
                    bubbleInteractiveContainer

                    if let msgReactions = message.reactions, !msgReactions.isEmpty {
                        reactionsOverlay(msgReactions)
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.01, anchor: isFromMe ? .bottomTrailing : .bottomLeading).combined(with: .opacity))
                    }
                }
                .padding(.bottom, (message.reactions?.isEmpty == false) ? 10 : 0)

                if showMeta {
                    metaRow
                }
            }

            if !isFromMe { Spacer(minLength: 56) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, showMeta ? 3.5 : 1.5)
    }

    @ViewBuilder
    private var bubbleInteractiveContainer: some View {
        let content = PeakMessageBubbleContent(
            message: message,
            peerUser: peerUser,
            isFromMe: isFromMe,
            repliedMessage: repliedMessage,
            isHighlighted: isHighlighted,
            isPreview: false,
            searchHighlightQuery: searchHighlightQuery,
            isSearchActiveMatch: isSearchActiveMatch,
            onOpenMovie: onOpenMovie,
            onPlayDirectly: onPlayDirectly,
            onJumpToMessage: onJumpToMessage
        )

        if message.type == .text {
            content
                .onTapGesture(count: 2) {
                    onReact("❤️", message)
                }
                .nativeMessageContextMenu(
                    myCurrentReaction: myCurrentReaction,
                    actions: contextActions,
                    previewCornerRadius: 20
                ) { emoji in
                    onReact(emoji, message)
                }
        } else {
            content
                .nativeMessageContextMenu(
                    myCurrentReaction: myCurrentReaction,
                    actions: contextActions,
                    previewCornerRadius: 18
                ) { emoji in
                    onReact(emoji, message)
                }
        }
    }

    private var metaRow: some View {
        HStack(spacing: 4) {
            Text(formatTime(ms: message.timestampMs))
                .font(.caption2)
                .foregroundColor(isFromMe ? outgoingMetaColor : .secondary)

            if isFromMe {
                switch message.deliveryStatus {
                case .sending:
                    Text("В очереди").font(.caption2)
                    Image(systemName: "clock")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(outgoingMetaColor)
                        .contentTransition(.symbolEffect(.replace))
                case .failed:
                    Button {
                        onRetry?(message)
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.red)
                            Text("Не удалось · Повторить")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.red)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                case .sent, .none:
                    Image(systemName: message.isRead == true ? "checkmark.circle.fill" : "checkmark.circle")
                        .font(.system(size: 11, weight: .medium))
                        .accessibilityLabel(message.isRead == true ? "Прочитано" : "Отправлено")
                        .foregroundColor(message.isRead == true ? outgoingReadCheckmarkColor : outgoingMetaColor)
                        .contentTransition(.symbolEffect(.replace))
                }
            }

            if message.isEdited == true {
                Text("изм.")
                    .font(.caption2)
                    .foregroundColor(isFromMe ? outgoingMetaColor : .secondary)
            }
        }
    }

    @ViewBuilder
    private func reactionsOverlay(_ reactionsDict: [String: String]) -> some View {
        let grouped = Dictionary(grouping: reactionsDict.values, by: { $0 })
            .map { (emoji: $0.key, count: $0.value.count) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.emoji < $1.emoji }
        let currentUserId = AuthRepository.shared.currentUser?.id ?? ""
        HStack(spacing: 4) {
            ForEach(grouped, id: \.emoji) { item in
                let isMyReaction = (reactionsDict[currentUserId] == item.emoji)
                Button {
                    onReact(item.emoji, message)
                } label: {
                    HStack(spacing: 3) {
                        Text(item.emoji)
                            .font(.system(size: 12.5))
                        if item.count > 1 {
                            Text("\(item.count)")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundColor(.primary)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule().fill(isMyReaction ? activeReactionBgColor : inactiveReactionBgColor)
                    )
                }
                .buttonStyle(PeakPressButtonStyle())
                .transition(reduceMotion ? .opacity : .scale(scale: 0.01, anchor: .center).combined(with: .opacity))
            }
        }
        .offset(y: 11)
        .padding(.horizontal, 8)
        .animation(.spring(response: 0.28, dampingFraction: 0.72), value: reactionsDict)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private func formatTime(ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        return Self.timeFormatter.string(from: date)
    }
}

// MARK: - Chat Info View (Aliased to Unified UserProfileDetailView)

public typealias ChatInfoView = UserProfileDetailView
