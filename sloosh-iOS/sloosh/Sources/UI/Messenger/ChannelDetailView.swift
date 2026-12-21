import SwiftUI
import UIKit
import Combine

public struct ChannelDetailView: View {
    public let channel: ChannelModel

    @ObservedObject private var authRepo = AuthRepository.shared
    private let repo = MessengerRepository.shared
    @Environment(\.dismiss) private var dismiss

    private enum ChannelSheetDestination: Identifiable {
        case movieSelector
        case search
        case forward(ForwardPayload)
        case directPlay(MediaCardPayload)

        var id: String {
            switch self {
            case .search: return "search"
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
    @State private var isMuted: Bool = false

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
    @State private var loadingPage = false
    @State private var loadFailed = false
    @State private var pendingSearchID: String?
    @State private var navigationTask: Task<Void, Never>?
    @State private var didRestore = false
    private var bookmarkKey: String {
        MessageReliability.key(owner: composer.owner, kind: "channel_position", destination: channel.id)
    }
    @State private var position = ScrollPosition(idType: String.self)

    @FocusState private var isInputFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    public init(channel: ChannelModel) {
        self.channel = channel
        _composer = State(initialValue: ComposerBuffer(owner: AuthRepository.shared.currentUser?.id ?? "", kind: "channel", destination: channel.id))
        self._currentChannel = State(initialValue: channel)
        _isSubscribed = State(initialValue: MessengerRepository.shared.isSubscribed(channelId: channel.id))
        var window = HistoryWindow()
        _posts = State(initialValue: window.select(MessengerRepository.shared.loadChannelPostsFromDisk(channelId: channel.id)))
        _history = State(initialValue: window)
        self._isMuted = State(initialValue: MessengerRepository.shared.isChannelMuted(channelId: channel.id))
    }

    private var channelCanvasBackground: Color {
        colorScheme == .dark ? Color.black : Color(UIColor.systemGroupedBackground)
    }

    private var isOwner: Bool {
        guard let currentUserId = authRepo.currentUser?.id else { return false }
        return currentChannel.ownerId == currentUserId
    }

    @State private var isSubscribed: Bool

    private var currentUserId: String {
        authRepo.currentUser?.id ?? ""
    }

    private var pinnedPost: ChannelPost? {
        if let pinnedId = currentChannel.pinnedPostId, let found = posts.first(where: { $0.id == pinnedId }) {
            return found
        }
        return posts.first(where: { $0.isPinned })
    }

    private var hasTextToSending: Bool {
        !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachedMedia != nil
    }

    private let inputBarHorizontalPadding: CGFloat = 12

    public var body: some View {
        ZStack {
            channelCanvasBackground.ignoresSafeArea()

            postsFeed
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 6) {
                        if let media = attachedMedia {
                            HStack(spacing: 10) {
                                Image(systemName: "film")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.primary)
                                Text(media.title)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .lineLimit(1)
                                Spacer()
                                Button {
                                    withAnimation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.16)) {
                                        attachedMedia = nil
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(6)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .padding(.horizontal, inputBarHorizontalPadding)
                            .transition(reduceMotion ? AnyTransition.opacity : .move(edge: .bottom).combined(with: .opacity))
                        }
                        if let editing = editingPost {
                            HStack(spacing: 10) {
                                Capsule()
                                    .fill(colorScheme == .dark ? Color.white : Color.black)
                                    .frame(width: 2.5, height: 32)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Редактирование поста")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Text(editing.text ?? "Медиа пост")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button {
                                    cancelEditing()
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(6)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .padding(.horizontal, inputBarHorizontalPadding)
                            .transition(reduceMotion ? AnyTransition.opacity : .move(edge: .bottom).combined(with: .opacity))
                        }

                        if isOwner {
                            if publishing {
                                ProgressView("Публикация…").font(.footnote)
                            } else if publicationFailed || (editingPost == nil && composer.draft.publicationID != nil) {
                                Button("Нет подтверждения · Повторить") { publishPostAction() }
                                    .font(.subheadline).frame(minHeight: 44)
                            }
                            authorBroadcastingBar
                        } else {
                            subscriberActionBar
                        }
                    }
                    .disabled(publishing)
                    .onChange(of: composer.value) { _, _ in publicationFailed = false }
                    .animation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.18), value: attachedMedia?.id)
                    .animation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.18), value: editingPost?.id)
                }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button {
                    isShowingInfo = true
                } label: {
                    VStack(spacing: 1) {
                        Text(currentChannel.name)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if connection.displayState == .live {
                            Text(currentChannel.formattedSubscriberCount)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            MessengerConnectionLabel(state: connection.displayState)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            .sharedBackgroundVisibility(.hidden)

            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    cancelNavigation()
                    activeSheet = .search
                } label: { Image(systemName: "magnifyingglass") }
                .accessibilityLabel("Поиск по каналу")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isShowingInfo = true
                } label: {
                    SlooshAvatarView(
                        avatarSource: currentChannel.avatarUrl,
                        fallbackText: currentChannel.name,
                        size: 36,
                        isChannel: false
                    )
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .frame(width: 44, height: 44)
                .accessibilityLabel("О канале: \(currentChannel.name)")
            }
            .sharedBackgroundVisibility(.hidden)
        }
        .toolbarVisibility(.hidden, for: .tabBar)
        .navigationDestination(isPresented: $isShowingInfo) {
            ChannelInfoView(channel: currentChannel)
        }
        .navigationDestination(item: $selectedMovieIdForDetails) { movieId in
            DetailsView(movieId: movieId, navigationTransitionID: nil, navigationTransitionNamespace: nil)
        }
        .sheet(item: $activeSheet, onDismiss: {
            if let id = pendingSearchID {
                pendingSearchID = nil
                revealPost(id)
            } else if let pending = pendingPlayerConfig {
                pendingPlayerConfig = nil
                activePlayerConfig = pending
            }
        }) { sheet in
            switch sheet {
            case .search:
                ConversationSearchView(source: .channel(currentChannel.id)) { id in
                    pendingSearchID = id
                    activeSheet = nil
                }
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
        .onReceive(repo.$subscribedChannels
            .map { channels in channels.contains { $0.id == channel.id } }
            .removeDuplicates()) { subscribed in
                isSubscribed = subscribed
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
            syncPosts(remoteList: cached)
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
            cancelNavigation()
            repo.clearActiveChannel(currentChannel.id)
        }
        .fullWidthSwipeBack()
        .tint(Color.primary)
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
                activeSheet = .forward(.channelPost(post: post, channelName: currentChannel.name))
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

    // MARK: - Posts Feed

    private var postsFeed: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    if let pinned = pinnedPost {
                        PinnedPostBar(
                            post: pinned,
                            onTap: { revealPost($0) },
                            onUnpin: isOwner ? {
                                togglePin(post: pinned)
                            } : nil
                        )
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                    } else if let id = currentChannel.pinnedPostId {
                        Button { revealPost(id) } label: {
                            Label("К закреплённому посту", systemImage: "pin")
                                .font(.subheadline).frame(minHeight: 44)
                        }
                    }

                    if posts.isEmpty {
                        Group {
                            if connection.state == .offline { Text("Нет сети") }
                            else if loadFailed { Button("Повторить загрузку") { Task { await loadPosts() } } }
                            else { emptyStateView }
                        }
                            .frame(minHeight: max(200, geometry.size.height - 120))
                    } else {
                        Spacer(minLength: 0)

                        LazyVStack(spacing: 8) {
                            if !history.exhausted {
                                Button("Загрузить предыдущие") { loadPage(earlier: true) }
                                    .frame(minHeight: 44).disabled(loadingPage)
                            }
                            ForEach(posts) { post in
                                ChannelPostRowView(
                                    post: post,
                                    isAuthor: isOwner,
                                    currentUserId: currentUserId,
                                    contextActions: contextMenuActions(for: post),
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
                                .id(post.id)
                            }
                            if history.upper != nil {
                                Button("Загрузить следующие") { loadPage(earlier: false) }
                                    .frame(minHeight: 44).disabled(loadingPage)
                            }
                        }
                        .scrollTargetLayout()
                        .padding(.top, 8)
                        .padding(.bottom, 16)
                    }
                }
                .frame(minHeight: geometry.size.height)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .scrollPosition($position, anchor: .top)
            .defaultScrollAnchor(viewport.followsLatest ? .bottom : .top, for: .sizeChanges)
            .onScrollPhaseChange { _, phase in
                switch phase {
                case .tracking: cancelNavigation(); viewport.beginNavigation()
                case .interacting, .decelerating: viewport.beginNavigation()
                case .idle: viewport.endNavigation()
                default: break
                }
            }
            .onScrollGeometryChange(for: Bool.self) { scroll in
                MessengerTimelinePolicy.nearBottom(distance: scroll.contentSize.height + scroll.contentInsets.bottom
                    - scroll.containerSize.height - scroll.contentOffset.y)
            } action: { _, nearEnd in
                viewport.updateEndVisibility(nearEnd && history.upper == nil)
            }
            .onChange(of: posts.last?.id) { previous, latest in
                guard latest != nil, viewport.target == nil, history.upper == nil,
                      previous == nil || posts.contains(where: { $0.id == previous }),
                      viewport.shouldRevealAppend(outgoing: false, initial: previous == nil) else { return }
                position.scrollTo(edge: .bottom)
            }
            .overlay(alignment: .bottomTrailing) {
                ZStack {
                    if !viewport.followsLatest {
                        Button {
                            cancelNavigation()
                            history = HistoryWindow()
                            viewport.returnToLatest()
                            syncPosts(remoteList: repo.loadChannelPostsFromDisk(channelId: currentChannel.id))
                            withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) { position.scrollTo(edge: .bottom) }
                        } label: {
                            Label("К новым", systemImage: "arrow.down").font(.subheadline.weight(.medium))
                                .padding(.horizontal, 14).frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: Capsule())
                        .padding(12)
                        .transition(reduceMotion ? AnyTransition.opacity : .scale.combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? .easeOut(duration: 0.14) : .smooth(duration: 0.2), value: viewport.followsLatest)
            }
        }
    }

    // MARK: - Author Broadcasting Bar

    private var authorBroadcastingBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button {
                isInputFocused = false
                SlooshHaptics.selection()
                activeSheet = .movieSelector
            } label: {
                Image(systemName: attachedMedia != nil ? "film.fill" : "film")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .glassForeground()
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .glassEffect(.regular.interactive(), in: Circle())
            }
            .buttonStyle(.glassPress)
            .accessibilityLabel("Прикрепить фильм")

            HStack(alignment: .bottom, spacing: 8) {
                TextField("Опубликовать пост...", text: $composer.value.text, axis: .vertical)
                    .font(.body)
                    .foregroundColor(.primary)
                    .tint(colorScheme == .dark ? Color.white : Color.black)
                    .lineLimit(1...6)
                    .focused($isInputFocused)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 40)
            }
            .glassEffect(
                .regular.interactive(),
                in: RoundedRectangle(cornerRadius: 21, style: .continuous)
            )

            if hasTextToSending {
                Button {
                    publishPostAction()
                } label: {
                    Image(systemName: editingPost != nil ? "checkmark" : "arrow.up")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(colorScheme == .dark ? .black : .white)
                        .glassForeground(isInverted: true)
                        .frame(width: 44, height: 44)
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
        .padding(.horizontal, inputBarHorizontalPadding)
        .padding(.vertical, 6)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: hasTextToSending)
    }

    // MARK: - Subscriber Action Bar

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
                    .foregroundColor(.primary)
                    .glassForeground()
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .glassEffect(in: Capsule())
                }
                .buttonStyle(PeakPressButtonStyle())
            } else {
                Button {
                    subscribeAction()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus")
                            .font(.system(size: 15, weight: .bold))
                        Text("Подписаться")
                            .font(.system(size: 16, weight: .bold))
                    }
                    .foregroundColor(.primary)
                    .glassForeground()
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .glassEffect(in: Capsule())
                }
                .buttonStyle(PeakPressButtonStyle())
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 6)
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        AppEmptyStateView(
            icon: "bubble.left.and.bubble.right.fill",
            title: "Пока нет постов",
            description: isOwner
                ? "Опубликуйте ваш первый пост или прикрепите фильм для подписчиков!"
                : "Автор канала скоро опубликует первые новости!",
            style: .compact
        )
    }

    // MARK: - Actions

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
        let success = await repo.refreshChannelPosts(channelId: currentChannel.id)
        guard !Task.isCancelled else { return }
        loadFailed = !success
        syncPosts(remoteList: repo.loadChannelPostsFromDisk(channelId: currentChannel.id))
    }

    private func cancelNavigation() {
        navigationTask?.cancel()
        navigationTask = nil
        loadingPage = false
        viewport.cancelJump()
    }

    private func revealPost(_ id: String) {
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
            } else { viewport.beginJump(id) }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
                position.scrollTo(id: id, anchor: .center)
            }
        }
    }

    private func loadPage(earlier: Bool) {
        guard let edge = earlier ? history.lower : history.upper, !loadingPage else { return }
        cancelNavigation()
        loadingPage = true
        navigationTask = Task {
            let query: HistoryQuery = earlier ? .before(edge) : .after(edge)
            let rows = await repo.channelPage(channelId: currentChannel.id, query: query)
            guard !Task.isCancelled else { return }
            loadingPage = false
            guard let rows else {
                ToastManager.shared.show(title: connection.state == .offline ? "Нет сети" : "История недоступна", icon: "exclamationmark.circle")
                return
            }
            history.expand(rows.map(\.id), earlier: earlier)
            syncPosts(remoteList: repo.loadChannelPostsFromDisk(channelId: currentChannel.id))
        }
    }

    private func publishPostAction() {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !publishing, !text.isEmpty || attachedMedia != nil,
              let user = authRepo.currentUser, !user.isAnonymous, user.id == composer.owner else { return }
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
        isInputFocused = true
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
        SlooshHaptics.destructive()
        Task {
            if await repo.deleteChannelPost(channelId: currentChannel.id, postId: post.id) {
                syncPosts(remoteList: repo.loadChannelPostsFromDisk(channelId: currentChannel.id))
                if editingPost?.id == post.id { cancelEditing() }
                if currentChannel.pinnedPostId == post.id { currentChannel.pinnedPostId = nil }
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
        SlooshHaptics.action()
        Task {
            _ = await repo.subscribeToChannel(channel: currentChannel)
        }
    }

    private func toggleMuteAction() {
        SlooshHaptics.selection()
        isMuted.toggle()
        let newMuted = isMuted
        Task {
            await repo.setChannelMuted(channelId: currentChannel.id, isMuted: newMuted)
        }
    }
}
