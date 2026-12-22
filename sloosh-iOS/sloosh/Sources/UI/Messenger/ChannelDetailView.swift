import SwiftUI
import UIKit
import Combine

public struct ChannelDetailView: View {
    public let channel: ChannelModel

    @ObservedObject private var authRepo = AuthRepository.shared
    @ObservedObject private var repo = MessengerRepository.shared
    @Environment(\.dismiss) private var dismiss

    private enum ChannelSheetDestination: Identifiable {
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

    @State private var currentChannel: ChannelModel
    @State private var posts: [ChannelPost] = []
    @State private var composer: ComposerBuffer<MediaCardPayload>
    @State private var publishing = false
    @State private var publicationFailed = false
    private var inputText: String { composer.value.text }
    private var attachedMedia: MediaCardPayload? {
        get { composer.value.media }
        nonmutating set { composer.value.media = newValue }
    }
    @State private var editingPost: ChannelPost? = nil
    @State private var isShowingInfo: Bool = false
    @State private var isSubscriptionBusy: Bool = false

    @State private var selectedMovieIdForDetails: String? = nil
    @State private var activeSheet: ChannelSheetDestination? = nil
    @State private var pendingPlayerConfig: PlayerConfig? = nil
    @State private var activePlayerConfig: PlayerConfig? = nil

    @State private var pendingReactionOverrides: [String: String] = [:]

    @State private var postToDelete: ChannelPost? = nil
    @State private var showDeletePostAlert: Bool = false
    @ObservedObject private var connection = MessengerConnectionMonitor.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var viewport = MessengerTimelineViewport()
    @State private var history = HistoryWindow()
    @State private var pageTask: Task<Void, Never>?
    @State private var scrollingHistory = false
    @State private var manualScrollGeneration = 0
    @State private var pageFailed = false
    @State private var expandedTail: String?
    @State private var loadFailed = false
    @State private var navigationTask: Task<Void, Never>?
    @State private var didRestore = false
    @State private var timelineOverflows = false
    @State private var composerHeight = ChatComposerLayout.singleLineHeight
    @Namespace private var composerGlass

    // Inline Telegram-style search state
    @State private var isSearchingInChannel = false
    @State private var searchState = InChatSearchState()
    @State private var lastSearchedTerm = ""
    @State private var searchGeneration = 0
    @State private var searchTask: Task<Void, Never>?
    @State private var isPressingHeader = false
    @State private var highlightedPostId: String? = nil
    @State private var highlightResetTask: Task<Void, Never>? = nil

    private var bookmarkKey: String {
        MessageReliability.key(owner: composer.owner, kind: "channel_position", destination: channel.id)
    }
    @State private var position = ScrollPosition(idType: String.self)

    @FocusState private var isInputFocused: Bool
    @FocusState private var isSearchFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    public init(channel: ChannelModel) {
        self.channel = channel
        _composer = State(initialValue: ComposerBuffer(owner: AuthRepository.shared.currentUser?.id ?? "", kind: "channel", destination: channel.id))
        _currentChannel = State(initialValue: channel)
        var window = HistoryWindow()
        _posts = State(initialValue: window.select(MessengerRepository.shared.loadChannelPostsFromDisk(channelId: channel.id)))
        _history = State(initialValue: window)
    }

    private var liveChannel: ChannelModel {
        repo.subscribedChannels.first(where: { $0.id == currentChannel.id })
            ?? repo.publicChannels.first(where: { $0.id == currentChannel.id })
            ?? currentChannel
    }

    private var channelCanvasBackground: Color {
        colorScheme == .dark ? Color.black : Color(UIColor.systemGroupedBackground)
    }

    private var isOwner: Bool {
        guard let currentUserId = authRepo.currentUser?.id else { return false }
        return liveChannel.ownerId == currentUserId
    }

    private var isSubscribed: Bool {
        repo.isSubscribed(channelId: liveChannel.id)
    }

    private var isMuted: Bool {
        repo.isChannelMuted(channelId: liveChannel.id)
    }

    private var currentUserId: String {
        authRepo.currentUser?.id ?? ""
    }

    private var pinnedPost: ChannelPost? {
        if let pinnedId = liveChannel.pinnedPostId, let found = posts.first(where: { $0.id == pinnedId }) {
            return found
        }
        return posts.first(where: { $0.isPinned })
    }

    private var hasTextToSending: Bool {
        !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachedMedia != nil
    }

    private var isExpandedInput: Bool {
        attachedMedia != nil || editingPost != nil
    }

    private var postStubs: [MessengerMessageStub] {
        posts.map { post in
            MessengerMessageStub(
                id: post.id,
                senderId: post.authorId,
                timestampMs: post.timestampMs,
                hasReactions: false,
                isPendingOrFailed: false
            )
        }
    }

    public var body: some View {
        let activeChannel = liveChannel
        ZStack {
            channelCanvasBackground.ignoresSafeArea()

            // Extend to the device edge while keeping native keyboard avoidance, matching ChatDetailView.
            postsFeed(activeChannel: activeChannel)
                .ignoresSafeArea(.container, edges: .bottom)
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: isSearchingInChannel)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(activeChannel.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if connection.displayState == .live {
                        Text(activeChannel.formattedSubscriberCount)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        MessengerConnectionLabel(state: connection.displayState)
                    }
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
                    if isSearchingInChannel {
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
                .accessibilityHint("Открыть информацию о канале. Удерживайте для поиска постов.")
                .accessibilityAction(named: "Поиск в канале") {
                    beginInChatSearch()
                }
            }
            .sharedBackgroundVisibility(.hidden)

            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isSearchFocused = false
                    isShowingInfo = true
                } label: {
                    SlooshAvatarView(
                        avatarSource: activeChannel.avatarUrl,
                        fallbackText: activeChannel.name,
                        size: 36,
                        accentColor: activeChannel.displayAccentColor,
                        isChannel: true
                    )
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .frame(width: 44, height: 44)
                .accessibilityLabel("О канале: \(activeChannel.name)")
            }
            .sharedBackgroundVisibility(.hidden)
        }
        .toolbarVisibility(.hidden, for: .tabBar)
        .navigationDestination(isPresented: $isShowingInfo) {
            ChannelInfoView(
                channel: activeChannel,
                onChannelUpdated: { updated in
                    self.currentChannel = updated
                },
                onChannelDeleted: {
                    dismiss()
                }
            )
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
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.18)) {
                        self.attachedMedia = selected
                    }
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
        .fullScreenCover(item: $activePlayerConfig, onDismiss: {
            activePlayerConfig = nil
        }) { config in
            PlayerView(config: config)
                .preferredColorScheme(.dark)
                .environment(\.colorScheme, .dark)
        }
        .confirmationDialog(
            "Удалить пост?",
            isPresented: $showDeletePostAlert,
            titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) {
                if let p = postToDelete {
                    deletePostAction(p)
                }
            }
            Button("Отмена", role: .cancel) {}
        }
        .task(id: scenePhase == .active ? connection.state : .offline) {
            guard scenePhase == .active, connection.state != .offline else { return }
            SlooshRealtimeClient.shared.subscribeChannels(ids: [currentChannel.id])
            while !Task.isCancelled {
                await loadPosts()
                if connection.state == .live && !loadFailed { return }
                try? await Task.sleep(for: .seconds(4))
            }
        }
        .onReceive(repo.realtimeChannelEventPublisher) { event in
            guard event.channelId == currentChannel.id else { return }
            let cached = repo.loadChannelPostsFromDisk(channelId: currentChannel.id)
            if event.action == "pin" || event.action == "delete" {
                if cached.first(where: { $0.id == event.postId })?.isPinned == true {
                    currentChannel.pinnedPostId = event.postId
                } else if currentChannel.pinnedPostId == event.postId {
                    currentChannel.pinnedPostId = nil
                }
            }
            if event.action == "post", event.actorUid != currentUserId, history.upper != nil {
                viewport.noteNewMessages()
            }
            syncPosts(remoteList: cached)
        }
        .onChange(of: searchState.query) { _, _ in
            guard isSearchingInChannel else { return }
            scheduleInChatSearch()
        }
        .onChange(of: searchGeneration) { _, _ in
            guard isSearchingInChannel else { return }
            scheduleInChatSearch(debounce: false)
        }
        .onAppear {
            repo.setActiveChannel(currentChannel.id)
            guard !didRestore else { return }
            didRestore = true
            let cached = repo.loadChannelPostsFromDisk(channelId: currentChannel.id)
            if let id = UserDefaults.standard.string(forKey: bookmarkKey), cached.contains(where: { $0.id == id }) {
                viewport.beginJump(id)
                history = HistoryWindow.around(id, in: cached) ?? HistoryWindow()
                syncPosts(remoteList: cached)
                position.scrollTo(id: id, anchor: .top)
            }
        }
        .onDisappear {
            if viewport.followsLatest { UserDefaults.standard.removeObject(forKey: bookmarkKey) }
            else if let id = position.viewID(type: String.self) ?? viewport.target {
                UserDefaults.standard.set(id, forKey: bookmarkKey)
            }
            searchTask?.cancel()
            searchTask = nil
            highlightResetTask?.cancel()
            highlightResetTask = nil
            isSearchFocused = false
            cancelNavigation()
            repo.clearActiveChannel(currentChannel.id)
        }
        .fullWidthSwipeBack()
        .tint(Color.primary)
    }

    // MARK: - Bottom Composer Area (Exact ChatDetailView Layout Parity)

    private var bottomComposerArea: some View {
        VStack(spacing: 6) {
            if isOwner {
                if publishing {
                    ProgressView("Публикация…").font(.footnote)
                } else if publicationFailed || (editingPost == nil && composer.draft.publicationID != nil) {
                    Button("Нет подтверждения · Повторить") { publishPostAction() }
                        .font(.subheadline)
                        .frame(minHeight: 44)
                }
                authorBroadcastingBar
            } else {
                subscriberActionBar
            }
        }
        .disabled(publishing)
        .onChange(of: composer.value) { _, _ in publicationFailed = false }
    }

    // MARK: - Context Menu Actions

    private func contextMenuActions(for post: ChannelPost) -> [MessageContextAction] {
        var list: [MessageContextAction] = [
            MessageContextAction(
                id: "forward",
                title: "Переслать",
                systemImage: "arrowshape.turn.up.right"
            ) {
                isInputFocused = false
                activeSheet = .forward(.channelPost(post: post, channelName: liveChannel.name))
            }
        ]

        if let text = post.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            list.append(
                MessageContextAction(
                    id: "copy",
                    title: "Скопировать текст",
                    systemImage: "doc.on.doc"
                ) {
                    UIPasteboard.general.string = text
                    SlooshHaptics.copy()
                    ToastManager.shared.show(title: "Скопировано", icon: "doc.on.doc")
                }
            )
        }

        if isOwner {
            list.append(
                MessageContextAction(
                    id: "pin",
                    title: post.isPinned ? "Открепить" : "Закрепить",
                    systemImage: post.isPinned ? "pin.slash" : "pin"
                ) {
                    togglePin(post: post)
                }
            )
            list.append(
                MessageContextAction(
                    id: "edit",
                    title: "Редактировать",
                    systemImage: "pencil"
                ) {
                    if isSearchingInChannel {
                        endInChatSearch()
                    }
                    startEditing(post: post)
                }
            )
            list.append(
                MessageContextAction(
                    id: "delete",
                    title: "Удалить пост",
                    systemImage: "trash",
                    isDestructive: true
                ) {
                    postToDelete = post
                    showDeletePostAlert = true
                }
            )
        }

        return list
    }

    // MARK: - Posts Feed (Exact ChatDetailView Layout, Scroll Physics & Jump Button Parity)

    private enum ChannelSpace: Hashable { case viewport }

    private func postsFeed(activeChannel: ChannelModel) -> some View {
        let stubs = postStubs
        return GeometryReader { bounds in
            let visibleBottom = ChatComposerLayout.visibleBottom(height: bounds.size.height, barHeight: composerHeight)
            let canMeasureEnd = didRestore && !posts.isEmpty
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(posts.enumerated(), id: \.element.id) { index, post in
                            let showDate = MessengerGroupingPolicy.shouldShowDateSeparator(at: index, in: stubs)
                            VStack(spacing: 0) {
                                if showDate {
                                    Text(MessengerGroupingPolicy.formatDateHeader(timestampMs: post.timestampMs))
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 5)
                                        .glassEffect(.regular, in: Capsule())
                                        .padding(.top, 12)
                                        .padding(.bottom, 8)
                                }

                                ChannelPostRowView(
                                    post: post,
                                    isAuthor: isOwner,
                                    currentUserId: currentUserId,
                                    contextActions: contextMenuActions(for: post),
                                    isHighlighted: highlightedPostId == post.id,
                                    searchHighlightQuery: (isSearchingInChannel && !searchState.term.isEmpty) ? searchState.term : nil,
                                    isSearchActiveMatch: isSearchingInChannel && searchState.activeHit?.id == post.id,
                                    onOpenDetails: { movieId in
                                        selectedMovieIdForDetails = movieId
                                    },
                                    onPlayDirectly: { media in
                                        activeSheet = .directPlay(media)
                                    },
                                    onToggleReaction: { emoji in
                                        toggleReaction(emoji: emoji, on: post)
                                    }
                                )
                            }
                            .id(post.id)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.vertical, 8)
                    .onGeometryChange(for: ChatEndPosition.self) { content in
                        guard canMeasureEnd else { return .pending }
                        let bottom = content.frame(in: .named(ChannelSpace.viewport)).maxY
                        return ChatEndPosition(distance: bottom - visibleBottom)
                    } action: { endPosition in
                        guard endPosition != .pending else { return }
                        viewport.updateEndVisibility(endPosition != .history && history.upper == nil)
                        if history.upper == nil, let lastID = posts.last?.id,
                           viewport.needsOpeningCorrection(endPosition, hasMessages: true) {
                            if endPosition == .gap {
                                position.scrollTo(id: lastID, anchor: .bottom)
                            } else {
                                // Include the stack's trailing padding once the card has a measured height.
                                scrollToLatest(animated: false)
                            }
                        }
                        if viewport.isNearEnd && history.upper == nil {
                            markVisiblePostsRead()
                        }
                    }
                }
                .scrollPosition($position, anchor: .top)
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
                .onChange(of: posts.last?.id) { previous, latest in
                    if let expandedTail {
                        self.expandedTail = nil
                        if latest == expandedTail { return }
                    }
                    guard latest != nil, let last = posts.last, viewport.target == nil, history.upper == nil else { return }
                    if previous == nil { markVisiblePostsRead() }
                    if let previous, !posts.contains(where: { $0.id == previous }) { return }
                    let appendedIncomingCount: Int
                    if let previous, let previousIndex = posts.lastIndex(where: { $0.id == previous }), previousIndex + 1 < posts.count {
                        appendedIncomingCount = posts[(previousIndex + 1)...].filter { $0.authorId != currentUserId }.count
                    } else {
                        appendedIncomingCount = last.authorId == currentUserId ? 0 : 1
                    }
                    if viewport.shouldRevealAppend(
                        outgoing: last.authorId == currentUserId && appendedIncomingCount == 0,
                        initial: previous == nil,
                        count: appendedIncomingCount
                    ) {
                        scrollToLatest(animated: true)
                        markVisiblePostsRead()
                    }
                }
                .overlay {
                    if posts.isEmpty {
                        Group {
                            if connection.state == .offline {
                                Text("Нет сети")
                                    .foregroundStyle(.secondary)
                            } else if loadFailed {
                                Button("Повторить загрузку") { Task { await loadPosts() } }
                                    .buttonStyle(.glass)
                            } else {
                                emptyStateView
                            }
                        }
                    }
                }

                if isSearchingInChannel && searchState.isShowingResultsList && !searchState.hits.isEmpty {
                    ChatInlineSearchResultsOverlay(
                        state: searchState,
                        channel: activeChannel,
                        background: channelCanvasBackground,
                        onSelectHit: selectSearchHit,
                        onLoadMore: { loadMoreSearchResults(autoAdvanceFrom: nil) },
                        onRetry: retryInChatSearch
                    )
                    .transition(.opacity)
                }
            }
            // Only the composer owns the inset. iOS fades the scroll edge as
            // rows pass behind it. The floating arrow never grows that inset.
            .safeAreaBar(edge: .bottom, spacing: 0) {
                Group {
                    if isSearchingInChannel {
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
                            onStepOlder: stepSearchOlder,
                            onStepNewer: stepSearchNewer,
                            onRetry: retryInChatSearch
                        )
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    } else {
                        bottomComposerArea
                            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    composerHeight = height
                }
            }
            .coordinateSpace(name: ChannelSpace.viewport)
            .safeAreaBar(edge: .top, spacing: 0) {
                VStack(spacing: 6) {
                    if isSearchingInChannel {
                        ChatInlineSearchBar(
                            query: $searchState.query,
                            isBusy: searchState.isSearching || searchState.isLoadingMore,
                            isFocused: $isSearchFocused,
                            onSubmit: handleSearchSubmit,
                            onClear: clearInChatSearchQuery,
                            onCancel: endInChatSearch
                        )
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    } else if let pinned = pinnedPost {
                        PinnedPostBar(
                            post: pinned,
                            onTap: { revealPost($0) },
                            onUnpin: isOwner ? {
                                togglePin(post: pinned)
                            } : nil
                        )
                        .padding(.horizontal, 12)
                        .padding(.top, 4)
                        .padding(.bottom, 6)
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    } else if let id = activeChannel.pinnedPostId {
                        Button { revealPost(id) } label: {
                            Label("К закреплённому посту", systemImage: "pin")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .glassForeground()
                                .padding(.horizontal, 16)
                                .frame(height: 38)
                        }
                        .buttonStyle(.glassPress)
                        .glassEffect(.regular.interactive(), in: Capsule())
                        .padding(.top, 4)
                        .padding(.bottom, 6)
                    }
                }
            }

            // Use the reader's coordinates outside both safe-area bars. The
            // button and its hit target end above the measured composer.
            if !isSearchingInChannel, let buttonBottom = ChatComposerLayout.latestButtonBottom(visibleBottom: visibleBottom) {
                latestButtonOverlay
                    .frame(width: bounds.size.width, height: buttonBottom, alignment: .bottomTrailing)
            }
        }
    }

    private var latestButtonOverlay: some View {
        let show = !posts.isEmpty && viewport.showsLatestButton(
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
                syncPosts(remoteList: repo.loadChannelPostsFromDisk(channelId: currentChannel.id))
            }
            // Keep the loaded rows stable during deceleration. Only geometry
            // confirms arrival and clears the badge.
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.26), completionCriteria: .removed) {
                position.scrollTo(edge: .bottom)
            } completion: {
                guard generation == manualScrollGeneration, viewport.target == nil,
                      !viewport.isNearEnd, history.upper == nil, let lastID = posts.last?.id else { return }
                // A flick can interrupt the edge animation. Resolve against the
                // measured row once, unless a newer gesture took over.
                position.scrollTo(id: lastID, anchor: .bottom)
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
                ? "К новым постам: \(viewport.newMessagesCount)"
                : "К последнему посту"
        )
        .padding(.top, 10 - ChatComposerLayout.arrowHitSlop)
        .padding(.horizontal, ChatComposerLayout.horizontalMargin(focused: isInputFocused) - ChatComposerLayout.arrowHitSlop)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: isInputFocused)
        .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.2), value: viewport.newMessagesCount)
    }

    private func scrollToLatest(animated: Bool) {
        withAnimation(animated && !reduceMotion ? .smooth(duration: 0.23) : nil) {
            position.scrollTo(edge: .bottom)
        }
    }

    // MARK: - Author Broadcasting Bar (Exact ChatDetailView Input Bar Parity)

    private var attachmentAndTextField: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button {
                isInputFocused = false
                SlooshHaptics.selection()
                activeSheet = .movieSelector
            } label: {
                Image(systemName: attachedMedia != nil ? "film.fill" : "film")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.primary)
                    .glassForeground()
                    .frame(width: ChatComposerLayout.controlSize, height: ChatComposerLayout.controlSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.glassPress)
            .glassEffect(.regular.interactive(), in: .circle)
            .glassEffectID("attachment", in: composerGlass)
            .accessibilityLabel("Прикрепить фильм")

            VStack(alignment: .leading, spacing: 0) {
                if let editing = editingPost {
                    HStack(spacing: 8) {
                        Capsule()
                            .fill(colorScheme == .dark ? Color.white : Color.black)
                            .frame(width: 2.5, height: 36)

                        VStack(alignment: .leading, spacing: 3) {
                            Text("Редактирование поста")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(colorScheme == .dark ? .white : .primary)
                                .lineLimit(1)

                            Text(editing.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? (editing.text ?? "") : "Медиа пост")
                                .font(.system(size: 13.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        Button {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82)) {
                                cancelEditing()
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.secondary)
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
                } else if let media = attachedMedia {
                    HStack(spacing: 8) {
                        Capsule()
                            .fill(colorScheme == .dark ? Color.white : Color.black)
                            .frame(width: 2.5, height: 36)

                        VStack(alignment: .leading, spacing: 3) {
                            Text("Прикреплённый фильм")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(colorScheme == .dark ? .white : .primary)
                                .lineLimit(1)

                            Text(media.title)
                                .font(.system(size: 13.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        Button {
                            withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82)) {
                                attachedMedia = nil
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.secondary)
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

                TextField("Опубликовать пост", text: $composer.value.text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 17))
                    .foregroundStyle(.primary)
                    .tint(colorScheme == .dark ? Color.white : Color.black)
                    .lineLimit(1...6)
                    .focused($isInputFocused)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, minHeight: ChatComposerLayout.controlSize, alignment: .leading)
            }
            .padding(.horizontal, 14)
            .glassEffect(
                .regular.interactive(),
                in: RoundedRectangle(cornerRadius: ChatComposerLayout.controlSize / 2, style: .continuous)
            )
            .glassEffectID("textField", in: composerGlass)
        }
    }

    private var authorBroadcastingBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            GlassEffectContainer(spacing: 8) {
                attachmentAndTextField
            }

            if hasTextToSending {
                Button {
                    publishPostAction()
                } label: {
                    Image(systemName: editingPost != nil ? "checkmark" : "arrow.up")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(colorScheme == .dark ? .black : .white)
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
                .disabled(connection.state == .offline)
                .accessibilityLabel(editingPost == nil ? "Опубликовать" : "Сохранить")
            }
        }
        .padding(.top, ChatComposerLayout.topSpacing)
        .padding(.horizontal, ChatComposerLayout.horizontalMargin(focused: isInputFocused))
        .padding(.bottom, ChatComposerLayout.bottomMargin(focused: isInputFocused))
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: isInputFocused)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: hasTextToSending)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: isExpandedInput)
    }

    // MARK: - Subscriber Action Bar (Exact ChatComposerLayout Margins)

    private var subscriberActionBar: some View {
        HStack(spacing: 12) {
            if isSubscribed {
                Button {
                    toggleMuteAction()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: isMuted ? "bell.fill" : "bell.slash.fill")
                            .font(.system(size: 15, weight: .semibold))
                        Text(isMuted ? "Включить звук" : "Без звука")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundStyle(.primary)
                    .glassForeground()
                    .frame(maxWidth: .infinity)
                    .frame(height: ChatComposerLayout.controlSize)
                    .contentShape(Capsule())
                }
                .buttonStyle(.glassPress)
                .glassEffect(.regular.interactive(), in: Capsule())
            } else {
                Button {
                    subscribeAction()
                } label: {
                    HStack(spacing: 8) {
                        if isSubscriptionBusy {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "plus")
                                .font(.system(size: 15, weight: .bold))
                        }
                        Text("Подписаться")
                            .font(.system(size: 16, weight: .bold))
                    }
                    .foregroundStyle(.primary)
                    .glassForeground()
                    .frame(maxWidth: .infinity)
                    .frame(height: ChatComposerLayout.controlSize)
                    .contentShape(Capsule())
                }
                .disabled(isSubscriptionBusy)
                .buttonStyle(.glassPress)
                .glassEffect(.regular.interactive(), in: Capsule())
            }
        }
        .padding(.top, ChatComposerLayout.topSpacing)
        .padding(.horizontal, ChatComposerLayout.horizontalMargin(focused: false))
        .padding(.bottom, ChatComposerLayout.bottomMargin(focused: false))
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        AppEmptyStateView(
            icon: "megaphone.fill",
            title: "Пока нет постов",
            description: isOwner
                ? "Опубликуйте первый пост или прикрепите фильм для подписчиков."
                : "Автор канала скоро опубликует первые новости.",
            style: .compact
        )
    }

    // MARK: - Actions

    private func markVisiblePostsRead() {
        guard scenePhase == .active, viewport.followsLatest, viewport.isNearEnd,
              viewport.target == nil, history.upper == nil, let latest = posts.last else { return }
        repo.markChannelAsRead(channelId: currentChannel.id, upToMs: latest.timestampMs)
    }

    private func syncPosts(remoteList: [ChannelPost]) {
        let uid = currentUserId
        var mergedRemote: [ChannelPost] = []
        if viewport.followsLatest && posts.count < HistoryQuery.size { history.lower = nil }
        for remotePost in history.select(remoteList) {
            var post = remotePost
            if let override = pendingReactionOverrides[post.id] {
                var reactions = post.reactions ?? [:]
                reactions[uid] = override.isEmpty ? nil : override
                post.reactions = reactions
            }
            mergedRemote.append(post)
        }

        if posts != mergedRemote { posts = mergedRemote }
    }

    private func loadPosts() async {
        var recent: [String] = []
        let success = await repo.refreshChannelPosts(channelId: currentChannel.id) { recent = $0 }
        guard !Task.isCancelled else { return }
        loadFailed = !success
        syncPosts(remoteList: repo.loadChannelPostsFromDisk(channelId: currentChannel.id))
        if success { history.confirmLatest(recent) }
        if viewport.isNearEnd && history.upper == nil {
            markVisiblePostsRead()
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

    private func triggerHighlight(for postId: String) {
        highlightResetTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            highlightedPostId = postId
        }
        highlightResetTask = Task {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.35)) {
                    if highlightedPostId == postId {
                        highlightedPostId = nil
                    }
                }
            }
        }
    }

    private func revealPost(_ id: String, persistentHighlight: Bool = false) {
        cancelNavigation()
        let channelID = currentChannel.id
        navigationTask = Task {
            if !posts.contains(where: { $0.id == id }) {
                if connection.state != .offline {
                    let page = await repo.channelPage(channelId: channelID, query: .before(id))
                    guard !Task.isCancelled else { return }
                    guard page?.contains(where: { $0.id == id }) == true else {
                        ToastManager.shared.show(title: page == nil ? "Не удалось загрузить пост" : "Пост недоступен", icon: "exclamationmark.circle")
                        return
                    }
                    _ = await repo.channelPage(channelId: channelID, query: .after(id))
                }
                guard !Task.isCancelled else { return }
                let cached = repo.loadChannelPostsFromDisk(channelId: channelID)
                guard let context = HistoryWindow.around(id, in: cached) else {
                    ToastManager.shared.show(title: connection.state == .offline ? "Нет сети" : "Пост недоступен", icon: "exclamationmark.circle")
                    return
                }
                viewport.beginJump(id)
                history = context
                syncPosts(remoteList: cached)
                await Task.yield()
            } else { viewport.beginJump(id) }
            guard !Task.isCancelled, posts.contains(where: { $0.id == id }) else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
                position.scrollTo(id: id, anchor: .center)
            }
            if persistentHighlight {
                highlightResetTask?.cancel()
                highlightResetTask = nil
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    highlightedPostId = id
                }
            } else {
                triggerHighlight(for: id)
            }
        }
    }

    // MARK: - Inline Channel Search

    private func beginInChatSearch() {
        SlooshHaptics.selection()
        cancelNavigation()
        searchTask?.cancel()
        searchTask = nil
        lastSearchedTerm = ""
        isInputFocused = false
        searchState = InChatSearchState()
        withAnimation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.12)) {
            isSearchingInChannel = true
        }
    }

    private func endInChatSearch() {
        navigationTask?.cancel()
        navigationTask = nil
        viewport.cancelJump()
        searchTask?.cancel()
        searchTask = nil
        let oldHighlight = searchState.activeHit?.id
        isSearchFocused = false
        lastSearchedTerm = ""
        withAnimation(reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.08)) {
            isSearchingInChannel = false
            searchState = InChatSearchState()
        }
        if let oldHighlight, highlightedPostId == oldHighlight {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                highlightedPostId = nil
            }
        }
    }

    private func clearInChatSearchQuery() {
        navigationTask?.cancel()
        navigationTask = nil
        viewport.cancelJump()
        searchTask?.cancel()
        searchTask = nil
        let oldHighlight = searchState.activeHit?.id
        lastSearchedTerm = ""
        searchState = InChatSearchState()
        if let oldHighlight, highlightedPostId == oldHighlight {
            highlightedPostId = nil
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
            if let oldHighlight, highlightedPostId == oldHighlight {
                highlightedPostId = nil
            }
            return
        }

        if lastSearchedTerm != term {
            let oldHighlight = searchState.activeHit?.id
            lastSearchedTerm = term
            searchState.resetForNewTerm()
            if let oldHighlight, highlightedPostId == oldHighlight {
                highlightedPostId = nil
            }
        } else {
            searchState.failed = false
            searchState.isSearching = true
        }

        let channelID = currentChannel.id
        let scrollGeneration = manualScrollGeneration
        searchTask = Task {
            if debounce {
                do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            }
            guard !Task.isCancelled, isSearchingInChannel, channelID == currentChannel.id,
                  searchState.term == term else { return }

            let offline = connection.state == .offline
            let diskRows = repo.loadChannelPostsFromDisk(channelId: channelID)
            let localHits = makeSearchHits(from: diskRows, matching: term)
            let prevActiveId = searchState.activeHit?.id

            if offline {
                searchState.applyBatch(localHits, nextCursor: nil, failed: false, isOffline: true, finished: true)
                if scrollGeneration == manualScrollGeneration, let activeId = searchState.activeHit?.id, activeId != prevActiveId {
                    revealPost(activeId, persistentHighlight: true)
                }
                return
            }

            if !localHits.isEmpty {
                searchState.applyBatch(localHits, nextCursor: nil, failed: false, isOffline: false, finished: false)
                if scrollGeneration == manualScrollGeneration, let activeId = searchState.activeHit?.id, activeId != prevActiveId {
                    revealPost(activeId, persistentHighlight: true)
                }
            }

            var collected: [ChatSearchHit] = []
            var seen = Set<String>()
            var cursor: String? = nil
            var pagesScanned = 0

            repeat {
                let query = cursor.map(HistoryQuery.before) ?? .latest
                let page = await repo.channelPage(channelId: channelID, query: query, cache: false)
                guard !Task.isCancelled, isSearchingInChannel, channelID == currentChannel.id,
                      searchState.term == term else { return }
                guard let page else {
                    searchState.applyBatch(collected, nextCursor: cursor, failed: true, isOffline: connection.state == .offline, finished: false)
                    return
                }
                pagesScanned += 1
                for hit in makeSearchHits(from: page, matching: term) where seen.insert(hit.id).inserted {
                    collected.append(hit)
                }
                let next = page.first?.id
                let full = page.count >= HistoryQuery.size + (cursor == nil ? 0 : 1)
                cursor = full && next != cursor ? next : nil
            } while cursor != nil && collected.count < ChatSearchMatcher.pageMatchBatch && pagesScanned < ChatSearchMatcher.maxPagesPerStep

            let olderCached = cursor.map { edge in localHits.filter { $0.id < edge } } ?? []
            let finalHits = ChatSearchMatcher.merge(olderCached, adding: collected)
            let beforeActive = searchState.activeHit?.id
            searchState.applyBatch(finalHits, nextCursor: cursor, failed: false, isOffline: false, finished: true, replacing: true)

            if scrollGeneration == manualScrollGeneration, let activeId = searchState.activeHit?.id, activeId != beforeActive {
                revealPost(activeId, persistentHighlight: true)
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

        let channelID = currentChannel.id
        searchState.isLoadingMore = true
        searchState.failed = false

        searchTask?.cancel()
        let scrollGeneration = manualScrollGeneration
        searchTask = Task {
            defer {
                if isSearchingInChannel && searchState.term == term {
                    searchState.isLoadingMore = false
                }
            }
            var cursor: String? = startCursor
            var newlyFound: [ChatSearchHit] = []
            var seen = Set(searchState.hits.map(\.id))
            var pagesScanned = 0

            repeat {
                guard let currentCursor = cursor else { break }
                let page = await repo.channelPage(channelId: channelID, query: .before(currentCursor), cache: false)
                guard !Task.isCancelled, isSearchingInChannel, channelID == currentChannel.id,
                      searchState.term == term else { return }
                guard let page else {
                    searchState.cursor = cursor
                    searchState.failed = true
                    return
                }
                pagesScanned += 1
                for hit in makeSearchHits(from: page, matching: term) where seen.insert(hit.id).inserted {
                    newlyFound.append(hit)
                }
                let next = page.first?.id
                let full = page.count >= HistoryQuery.size + 1
                cursor = full && next != currentCursor ? next : nil
            } while cursor != nil && newlyFound.count < ChatSearchMatcher.pageMatchBatch && pagesScanned < ChatSearchMatcher.maxPagesPerStep

            searchState.applyBatch(newlyFound, nextCursor: cursor, failed: false, isOffline: false, finished: true)

            if scrollGeneration == manualScrollGeneration, let previousActiveId, searchState.activeHit?.id == previousActiveId {
                if let hit = searchState.stepOlder(), hit.id != previousActiveId {
                    revealPost(hit.id, persistentHighlight: true)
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
            revealPost(hit.id, persistentHighlight: true)
        } else if searchState.cursor != nil {
            loadMoreSearchResults(autoAdvanceFrom: searchState.activeHit?.id)
        }
    }

    private func stepSearchNewer() {
        guard let hit = searchState.stepNewer() else { return }
        SlooshHaptics.selection()
        revealPost(hit.id, persistentHighlight: true)
    }

    private func selectSearchHit(_ hitId: String) {
        SlooshHaptics.selection()
        isSearchFocused = false
        var selected: ChatSearchHit?
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
            selected = searchState.select(hitId: hitId)
        }
        if let selected {
            revealPost(selected.id, persistentHighlight: true)
        }
    }

    private func makeSearchHits(from rows: [ChannelPost], matching term: String) -> [ChatSearchHit] {
        rows.compactMap { row in
            let text = ChatSearchMatcher.searchableText(
                text: row.text,
                mediaTitle: row.media?.title,
                watchPartyTitle: nil
            )
            guard !text.isEmpty, ChatSearchMatcher.matches(text, query: term) else { return nil }
            let hasBodyText = row.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            return ChatSearchHit(
                id: row.id,
                senderId: row.authorId,
                timestampMs: row.timestampMs,
                text: text,
                isMediaOnly: !hasBodyText && row.media != nil
            )
        }
    }

    private func loadPage(earlier: Bool) {
        guard pageTask == nil, !pageFailed, viewport.target == nil,
              let query = history.request(earlier: earlier) else { return }
        let destination = currentChannel.id
        pageTask = Task {
            defer { if !Task.isCancelled { pageTask = nil } }
            let page = await repo.channelPage(channelId: destination, query: query)
            guard !Task.isCancelled, destination == currentChannel.id,
                  query == history.request(earlier: earlier) else { return }
            guard let page else {
                pageFailed = true
                ToastManager.shared.show(title: connection.state == .offline ? "Нет сети" : "История недоступна", icon: "exclamationmark.circle")
                return
            }
            let previous = posts.last?.id
            history.expand(page.map(\.id), earlier: earlier)
            syncPosts(remoteList: repo.loadChannelPostsFromDisk(channelId: destination))
            if !earlier && previous != posts.last?.id { expandedTail = posts.last?.id }
        }
    }

    private func publishPostAction() {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !publishing, !text.isEmpty || attachedMedia != nil,
              let user = authRepo.currentUser, !user.isAnonymous, user.id == composer.owner else { return }
        guard text.utf16.count <= ChannelPolicy.maxPostTextLength else {
            ToastManager.shared.show(title: "Максимум 4 000 знаков", icon: "exclamationmark.circle")
            return
        }
        let editing = editingPost
        let destination = currentChannel.id
        if editing == nil && composer.draft.publicationID == nil {
            let time = repo.generateMonotonicTimestamp(after: posts.last?.timestampMs ?? 0)
            var draft = composer.draft
            draft.timestamp = time
            draft.publicationID = "post_\(time)_\(UUID().uuidString.lowercased())"
            composer.value = draft
        }
        let submitted = composer.value
        publishing = true
        publicationFailed = false
        Task {
            defer { publishing = false }
            let saved: Bool
            if let editing {
                saved = await repo.editChannelPost(channelId: destination, postId: editing.id,
                                                   newText: text.isEmpty ? nil : text, mediaPayload: submitted.media)
            } else if let id = submitted.publicationID, let time = submitted.timestamp {
                let post = ChannelPost(id: id, channelId: destination, authorId: user.id,
                    text: text.isEmpty ? nil : text, media: submitted.media, reactions: nil,
                    timestampMs: time, isPinned: false, isEdited: false, viewsCount: 1)
                saved = await repo.publishChannelPost(post) != nil
            } else { saved = false }
            guard currentUserId == user.id else { return }
            guard saved else { publicationFailed = true; return }
            SlooshHaptics.send()
            syncPosts(remoteList: repo.loadChannelPostsFromDisk(channelId: destination))
            if composer.value == submitted && editing?.id == editingPost?.id {
                if editing != nil { cancelEditing() }
                else { composer.value = .init() }
            }
        }
    }

    private func startEditing(post: ChannelPost) {
        guard !publishing else { return }
        editingPost = post
        composer.edit = .init(text: post.text ?? "", media: post.media)
        Task { @MainActor in
            await Task.yield()
            isInputFocused = true
        }
    }

    private func cancelEditing() {
        editingPost = nil
        composer.edit = nil
    }

    private func togglePin(post: ChannelPost) {
        Task {
            guard await repo.togglePinChannelPost(channelId: currentChannel.id, postId: post.id, isPinned: !post.isPinned) else {
                ToastManager.shared.show(title: "Закрепление не подтверждено", icon: "exclamationmark.circle")
                return
            }
            currentChannel.pinnedPostId = post.isPinned ? nil : post.id
            await loadPosts()
        }
    }

    private func deletePostAction(_ post: ChannelPost) {
        Task {
            if await repo.deleteChannelPost(channelId: currentChannel.id, postId: post.id) {
                SlooshHaptics.destructive()
                syncPosts(remoteList: repo.loadChannelPostsFromDisk(channelId: currentChannel.id))
                if editingPost?.id == post.id { cancelEditing() }
                if currentChannel.pinnedPostId == post.id { currentChannel.pinnedPostId = nil }
                if isSearchingInChannel {
                    searchState.removeHit(id: post.id)
                    if highlightedPostId == post.id {
                        highlightedPostId = searchState.activeHit?.id
                        if let nextId = searchState.activeHit?.id {
                            revealPost(nextId, persistentHighlight: true)
                        }
                    }
                }
            } else {
                ToastManager.shared.show(title: "Удаление не подтверждено", icon: "exclamationmark.circle")
            }
        }
    }

    private func toggleReaction(emoji: String, on post: ChannelPost) {
        let myId = currentUserId
        guard !myId.isEmpty else { return }
        SlooshHaptics.like()

        guard let i = posts.firstIndex(where: { $0.id == post.id }) else { return }
        let updated = MessengerReactionPolicy.toggled(current: posts[i].reactions, userId: myId, emoji: emoji)
        let desired = updated?[myId]
        pendingReactionOverrides[post.id] = desired ?? ""
        posts[i].reactions = updated
        let destination = currentChannel.id
        repo.setReaction(conversation: destination, id: post.id, channel: true, desired: desired) { saved in
            pendingReactionOverrides[post.id] = nil
            if !saved {
                syncPosts(remoteList: repo.loadChannelPostsFromDisk(channelId: destination))
                ToastManager.shared.show(title: "Реакция не сохранена", icon: "exclamationmark.circle")
            }
        }
    }

    private func subscribeAction() {
        guard !isSubscriptionBusy else { return }
        let target = liveChannel
        isSubscriptionBusy = true
        Task {
            let ok = await repo.subscribeToChannel(channel: target)
            isSubscriptionBusy = false
            if ok {
                SlooshHaptics.success()
            } else {
                SlooshHaptics.error()
                ToastManager.shared.show(title: "Не удалось подписаться", icon: "exclamationmark.circle")
            }
        }
    }

    private func toggleMuteAction() {
        let targetId = liveChannel.id
        let nextMuted = !isMuted
        SlooshHaptics.selection()
        Task {
            let saved = await repo.setChannelMuted(channelId: targetId, isMuted: nextMuted)
            if !saved {
                ToastManager.shared.show(title: "Уведомления обновлены локально", icon: "bell.slash")
            }
        }
    }
}
