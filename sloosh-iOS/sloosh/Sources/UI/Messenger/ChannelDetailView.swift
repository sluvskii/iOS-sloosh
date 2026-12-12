import SwiftUI
import UIKit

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
    @State private var inputText: String = ""
    @State private var attachedMedia: MediaCardPayload? = nil
    @State private var editingPost: ChannelPost? = nil
    @State private var isShowingInfo: Bool = false
    @State private var isMuted: Bool = false
    @State private var isSending: Bool = false

    @State private var selectedMovieIdForDetails: String? = nil
    @State private var activeSheet: ChannelSheetDestination? = nil
    @State private var pendingPlayerConfig: PlayerConfig? = nil
    @State private var activePlayerConfig: PlayerConfig? = nil

    @State private var pendingReactionOverrides: [String: (emoji: String?, expiresAt: Date)] = [:]

    @State private var postToDelete: ChannelPost? = nil
    @State private var showDeletePostAlert: Bool = false
    @State private var pollTask: Task<Void, Never>? = nil

    @FocusState private var isInputFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    public init(channel: ChannelModel) {
        self.channel = channel
        self._currentChannel = State(initialValue: channel)
        self._posts = State(initialValue: MessengerRepository.shared.loadChannelPostsFromDisk(channelId: channel.id))
        self._isMuted = State(initialValue: MessengerRepository.shared.isChannelMuted(channelId: channel.id))
    }

    private var channelCanvasBackground: Color {
        colorScheme == .dark ? Color.black : Color(UIColor.systemGroupedBackground)
    }

    private var isOwner: Bool {
        guard let currentUserId = authRepo.currentUser?.id else { return false }
        return currentChannel.ownerId == currentUserId
    }

    private var isSubscribed: Bool {
        repo.isSubscribed(channelId: currentChannel.id)
    }

    private var currentUserId: String {
        authRepo.currentUser?.id ?? ""
    }

    private var pinnedPost: ChannelPost? {
        if let pinnedId = currentChannel.pinnedPostId, let found = posts.first(where: { $0.id == pinnedId }) {
            return found
        }
        return posts.first(where: { $0.isPinned })
    }

    private var isMultilineInput: Bool {
        inputText.contains("\n") || inputText.count > 32
    }

    private var hasTextToSending: Bool {
        !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachedMedia != nil
    }

    private var inputBarCornerRadius: CGFloat {
        isMultilineInput ? 18 : 22
    }

    private var deviceBottomSafeArea: CGFloat {
        let scenes = UIApplication.shared.connectedScenes
        let windowScene = scenes.compactMap { $0 as? UIWindowScene }.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.compactMap { $0 as? UIWindowScene }.first
        let keyWindow = windowScene?.windows.first(where: { $0.isKeyWindow })
            ?? windowScene?.windows.first
        let bottom = keyWindow?.safeAreaInsets.bottom ?? 34
        return bottom > 0 ? bottom : 34
    }

    private var collapsedHorizontalPadding: CGFloat {
        min(20, max(12, deviceBottomSafeArea * 0.45))
    }

    private var inputBarHorizontalPadding: CGFloat {
        isInputFocused ? 8 : collapsedHorizontalPadding
    }

    private var inputBarVerticalPadding: CGFloat {
        isInputFocused ? 8 : 4
    }

    public var body: some View {
        ZStack {
            channelCanvasBackground.ignoresSafeArea()

            postsFeed
                .safeAreaInset(edge: .bottom) {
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
                                    withAnimation(.spring(duration: 0.28, bounce: 0.16)) {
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
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        } else if let editing = editingPost {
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
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        if isOwner {
                            authorBroadcastingBar
                        } else {
                            subscriberActionBar
                        }
                    }
                    .animation(.spring(duration: 0.3, bounce: 0.18), value: attachedMedia?.id)
                    .animation(.spring(duration: 0.3, bounce: 0.18), value: editingPost?.id)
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
                        Text(currentChannel.formattedSubscriberCount)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
            }
            .sharedBackgroundVisibility(.hidden)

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
                .frame(width: 36, height: 36)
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
            if let pending = pendingPlayerConfig {
                pendingPlayerConfig = nil
                DispatchQueue.main.async {
                    activePlayerConfig = pending
                }
            }
        }) { sheet in
            switch sheet {
            case .movieSelector:
                MovieSelectorSheet { selected in
                    withAnimation(.spring(duration: 0.3, bounce: 0.18)) {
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
        .task {
            SlooshRealtimeClient.shared.subscribeChannels(ids: [currentChannel.id])
            let cached = repo.loadChannelPostsFromDisk(channelId: currentChannel.id)
            if !cached.isEmpty {
                self.posts = cached
            }
            await loadPosts()
            startPolling()
        }
        .onReceive(repo.realtimeChannelEventPublisher) { event in
            guard event.channelId == currentChannel.id else { return }
            let cached = repo.loadChannelPostsFromDisk(channelId: currentChannel.id)
            if !cached.isEmpty || event.action == "delete" {
                syncPosts(remoteList: cached)
            }
            if event.action == "post" || event.action == "edit" {
                Task {
                    await loadPosts()
                }
            }
        }
        .onAppear {
            repo.setActiveChannel(currentChannel.id)
            startPolling()
        }
        .onDisappear {
            repo.clearActiveChannel(currentChannel.id)
            pollTask?.cancel()
            pollTask = nil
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
        ScrollViewReader { proxy in
            GeometryReader { geometry in
                ScrollView {
                    VStack(spacing: 0) {
                        if let pinned = pinnedPost {
                            PinnedPostBar(
                                post: pinned,
                                onTap: { postId in
                                    withAnimation {
                                        proxy.scrollTo(postId, anchor: .center)
                                    }
                                },
                                onUnpin: isOwner ? {
                                    Task {
                                        _ = await repo.togglePinChannelPost(channelId: currentChannel.id, postId: pinned.id, isPinned: false)
                                        await loadPosts()
                                    }
                                } : nil
                            )
                            .padding(.horizontal, 16)
                            .padding(.top, 4)
                        }

                        if posts.isEmpty {
                            emptyStateView
                                .frame(minHeight: max(200, geometry.size.height - 120))
                        } else {
                            Spacer(minLength: 0)

                            LazyVStack(spacing: 8) {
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
                                    .transition(
                                        .asymmetric(
                                            insertion: .move(edge: .bottom)
                                                .combined(with: .opacity)
                                                .combined(with: .scale(scale: 0.94, anchor: .bottomLeading)),
                                            removal: .opacity.combined(with: .scale(scale: 0.92))
                                        )
                                    )
                                    .id(post.id)
                                }
                            }
                            .padding(.top, 8)
                            .padding(.bottom, 16)
                        }
                    }
                    .frame(minHeight: geometry.size.height)
                }
                .scrollDismissesKeyboard(.interactively)
                .scrollEdgeEffectStyle(.soft, for: .all)
                .defaultScrollAnchor(.bottom)
                .onChange(of: posts.count) { oldCount, newCount in
                    if newCount > oldCount, let lastPost = posts.last {
                        withAnimation(.spring(duration: 0.34, bounce: 0.08)) {
                            proxy.scrollTo(lastPost.id, anchor: .bottom)
                        }
                    }
                }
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
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
                    .glassEffect(.regular.interactive(), in: Circle())
            }
            .buttonStyle(.glassPress)
            .accessibilityLabel("Прикрепить фильм")

            HStack(alignment: .bottom, spacing: 8) {
                TextField("Опубликовать пост...", text: $inputText, axis: .vertical)
                    .font(.system(size: 16))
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
                in: RoundedRectangle(cornerRadius: inputBarCornerRadius, style: .continuous)
            )
            .animation(.easeInOut(duration: 0.2), value: isMultilineInput)

            if hasTextToSending {
                Button {
                    publishPostAction()
                } label: {
                    Image(systemName: editingPost != nil ? "checkmark" : "arrow.up")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(colorScheme == .dark ? .black : .white)
                        .glassForeground(isInverted: true)
                        .frame(width: 40, height: 40)
                        .background(
                            Circle()
                                .fill(colorScheme == .dark ? Color.white : Color.black)
                        )
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .buttonStyle(.glassPress)
                .transition(
                    .asymmetric(
                        insertion: .scale(scale: 0.3).combined(with: .opacity).combined(with: .move(edge: .trailing)),
                        removal: .scale(scale: 0.3).combined(with: .opacity).combined(with: .move(edge: .trailing))
                    )
                )
                .disabled(isSending)
            }
        }
        .padding(.horizontal, inputBarHorizontalPadding)
        .padding(.vertical, inputBarVerticalPadding)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: isInputFocused)
        .animation(.spring(response: 0.32, dampingFraction: 0.78), value: hasTextToSending)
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
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let uid = currentUserId
        let now = Date()
        pendingReactionOverrides = pendingReactionOverrides.filter { $0.value.expiresAt > now }

        let pendingOptimistic = self.posts.filter { local in
            local.authorId == uid &&
            (nowMs - local.timestampMs) < 15_000 &&
            !remoteList.contains(where: { $0.id == local.id })
        }

        var mergedRemote: [ChannelPost] = []
        for remotePost in remoteList {
            var post = remotePost
            if let override = pendingReactionOverrides[post.id] {
                if remotePost.reactions?[uid] == override.emoji {
                    pendingReactionOverrides.removeValue(forKey: post.id)
                } else {
                    post.reactions = MessengerReactionPolicy.merged(
                        remote: remotePost.reactions,
                        hasPendingLocalOverride: true,
                        localEmoji: override.emoji,
                        userId: uid
                    )
                }
            }
            mergedRemote.append(post)
        }

        var merged = mergedRemote
        merged.append(contentsOf: pendingOptimistic)
        let sorted = merged.sorted(by: { $0.timestampMs < $1.timestampMs })
        if sorted != self.posts {
            if !self.posts.isEmpty {
                withAnimation(.spring(duration: 0.32, bounce: 0.12)) {
                    self.posts = sorted
                }
            } else {
                self.posts = sorted
            }
        }
    }

    private func loadPosts() async {
        let list = await repo.fetchChannelPosts(channelId: currentChannel.id)
        if !list.isEmpty {
            syncPosts(remoteList: list)
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled {
                let intervalNs: UInt64 = SlooshRealtimeClient.shared.isConnected
                    ? 20_000_000_000
                    : 2_500_000_000
                try? await Task.sleep(nanoseconds: intervalNs)
                if Task.isCancelled { break }
                guard NetworkMonitor.shared.isConnected else { continue }
                let list = await repo.fetchChannelPosts(channelId: currentChannel.id)
                await MainActor.run {
                    self.syncPosts(remoteList: list)
                }
            }
        }
    }

    private func publishPostAction() {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || attachedMedia != nil else { return }

        SlooshHaptics.send()

        if let editing = editingPost {
            var updated = editing
            updated.text = text.isEmpty ? nil : text
            updated.media = attachedMedia
            updated.isEdited = true

            if let idx = self.posts.firstIndex(where: { $0.id == editing.id }) {
                self.posts[idx] = updated
            }

            self.inputText = ""
            self.attachedMedia = nil
            self.editingPost = nil
            self.isSending = false

            Task {
                _ = await repo.editChannelPost(
                    channelId: currentChannel.id,
                    postId: updated.id,
                    newText: text,
                    mediaPayload: updated.media
                )
            }
        } else {
            guard let currentUser = AuthRepository.shared.currentUser, !currentUser.isAnonymous else { return }
            let maxExisting = self.posts.map(\.timestampMs).max() ?? 0
            let now = repo.generateMonotonicTimestamp(after: maxExisting)
            let postId = "post_\(now)_\(UUID().uuidString.prefix(6).lowercased())"
            let optimisticPost = ChannelPost(
                id: postId,
                channelId: currentChannel.id,
                authorId: currentUser.id,
                text: text.isEmpty ? nil : text,
                media: attachedMedia,
                reactions: nil,
                timestampMs: now,
                isPinned: false,
                isEdited: false,
                viewsCount: 1
            )

            withAnimation(.spring(duration: 0.34, bounce: 0.16)) {
                self.posts.append(optimisticPost)
                self.attachedMedia = nil
            }
            self.inputText = ""
            self.isSending = false

            Task {
                _ = await repo.publishChannelPost(optimisticPost)
            }
        }
    }

    private func startEditing(post: ChannelPost) {
        withAnimation(.spring(duration: 0.3, bounce: 0.18)) {
            editingPost = post
            inputText = post.text ?? ""
            attachedMedia = post.media
        }
        isInputFocused = true
    }

    private func cancelEditing() {
        withAnimation(.spring(duration: 0.28, bounce: 0.16)) {
            editingPost = nil
            inputText = ""
            attachedMedia = nil
        }
    }

    private func togglePin(post: ChannelPost) {
        Task {
            _ = await repo.togglePinChannelPost(channelId: currentChannel.id, postId: post.id, isPinned: !post.isPinned)
            await loadPosts()
        }
    }

    private func deletePostAction(_ post: ChannelPost) {
        SlooshHaptics.destructive()
        withAnimation(.easeInOut(duration: 0.22)) {
            self.posts.removeAll(where: { $0.id == post.id })
        }

        Task {
            _ = await repo.deleteChannelPost(channelId: currentChannel.id, postId: post.id)
        }
    }

    private func toggleReaction(emoji: String, on post: ChannelPost) {
        let myId = currentUserId
        guard !myId.isEmpty else { return }
        SlooshHaptics.like()

        let updatedReactions = MessengerReactionPolicy.toggled(
            current: post.reactions,
            userId: myId,
            emoji: emoji
        )
        pendingReactionOverrides[post.id] = (emoji: updatedReactions?[myId], expiresAt: Date().addingTimeInterval(8.0))

        var updatedPost = post
        updatedPost.reactions = updatedReactions

        if let idx = self.posts.firstIndex(where: { $0.id == post.id }) {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                self.posts[idx] = updatedPost
            }
        }

        repo.saveChannelPostsToDisk(self.posts, channelId: currentChannel.id)

        Task {
            _ = await repo.toggleChannelPostReaction(channelId: currentChannel.id, postId: post.id, emoji: emoji)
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
