import SwiftUI
import UIKit

public struct ChatDetailView: View {
    public let peerUser: SlooshUser

    @ObservedObject private var repo = MessengerRepository.shared
    @State private var messages: [ChatMessage] = []
    @State private var messageText: String = ""
    @State private var scrollOffset: CGFloat = 0
    @State private var isSending: Bool = false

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
    @State private var pollTask: Task<Void, Never>? = nil

    @State private var replyingMessage: ChatMessage? = nil
    @State private var editingMessage: ChatMessage? = nil

    @State private var jumpToMessageId: String? = nil
    @State private var highlightedMessageId: String? = nil
    @State private var highlightResetTask: Task<Void, Never>? = nil
    @State private var pendingReactionOverrides: [String: (emoji: String?, expiresAt: Date)] = [:]

    @State private var isPeerTyping: Bool = false
    @State private var typingExpiryTask: Task<Void, Never>? = nil
    @State private var livePresence: (isOnline: Bool, lastSeenMs: Int64?)

    @FocusState private var isInputFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    public init(peerUser: SlooshUser) {
        self.peerUser = peerUser
        let cached = UserPresenceService.shared.getCachedPresence(userId: peerUser.id) ?? (peerUser.isCurrentlyOnline, peerUser.lastSeenMs)
        _livePresence = State(initialValue: cached)
        let chatId = MessengerRepository.shared.getOrCreateChatId(peerUserId: peerUser.id)
        _messages = State(initialValue: MessengerRepository.shared.loadMessagesFromDisk(chatId: chatId))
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

            messageList
                .safeAreaInset(edge: .bottom) {
                    inputBar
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
                        Text(peerUser.displayTitle)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if isPeerTyping {
                            Text("печатает…")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                                .transition(.opacity)
                        } else {
                            let online = livePresence.isOnline || (peerUser.isCurrentlyOnline && livePresence.lastSeenMs == nil)
                            let lastSeen = livePresence.lastSeenMs ?? peerUser.lastSeenMs
                            Text(PresenceFormatter.formatLastSeen(isOnlineFlag: online, lastSeenMs: lastSeen))
                                .font(.system(size: 12, weight: online ? .medium : .regular))
                                .foregroundStyle(online ? .primary : .secondary)
                                .lineLimit(1)
                                .transition(.opacity)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint("Открыть профиль собеседника")
            }
            .sharedBackgroundVisibility(.hidden)

            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isShowingInfo = true
                } label: {
                    let online = livePresence.isOnline || (peerUser.isCurrentlyOnline && livePresence.lastSeenMs == nil)
                    SlooshAvatarView(
                        avatarSource: peerUser.avatarUrl,
                        fallbackText: peerUser.displayTitle,
                        size: 36,
                        showOnline: true,
                        isOnline: online
                    )
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .frame(width: 36, height: 36)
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
                DispatchQueue.main.async {
                    activePlayerConfig = pending
                }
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
                    withAnimation(.easeInOut(duration: 0.18)) {
                        self.messages[idx].deliveryStatus = event.status
                    }
                }
            }
        }
        .onReceive(repo.realtimeChatEventPublisher) { event in
            guard event.chatId == currentChatId else { return }
            let updatedList = repo.loadMessagesFromDisk(chatId: currentChatId)
            Task { @MainActor in
                await syncMessages(remoteList: updatedList)
            }
        }
        .onReceive(SlooshRealtimeClient.shared.presenceUpdatePublisher) { update in
            guard update.uid == peerUser.id else { return }
            let lastSeen: Int64? = update.lastSeenMs > 0 ? update.lastSeenMs : livePresence.lastSeenMs
            withAnimation(.easeInOut(duration: 0.2)) {
                self.livePresence = (update.isOnline, lastSeen)
            }
        }
        .onReceive(SlooshRealtimeClient.shared.typingPublisher) { event in
            guard event.chatId == currentChatId, event.senderUid == peerUser.id else { return }
            typingExpiryTask?.cancel()
            withAnimation(.easeInOut(duration: 0.18)) {
                self.isPeerTyping = event.isTyping
            }
            if event.isTyping {
                typingExpiryTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        self.isPeerTyping = false
                    }
                }
            }
        }
        .task {
            let chatId = currentChatId
            UserPresenceService.shared.subscribe(uids: [peerUser.id])
            if let cachedPresence = UserPresenceService.shared.getCachedPresence(userId: peerUser.id) {
                self.livePresence = cachedPresence
            }
            let cached = repo.loadMessagesFromDisk(chatId: chatId)
            if !cached.isEmpty {
                self.messages = cached
            }
            await loadMessages()
            startPolling()

            let fetched = await UserPresenceService.shared.fetchUserPresence(userId: peerUser.id)
            self.livePresence = UserPresenceService.shared.getCachedPresence(userId: peerUser.id) ?? fetched
        }
        .onChange(of: messageText) { _, newVal in
            let chatId = currentChatId
            if !newVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                UserPresenceService.shared.sendTyping(chatId: chatId, peerUserId: peerUser.id)
            } else {
                UserPresenceService.shared.clearTyping(chatId: chatId, peerUserId: peerUser.id)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            let chatId = currentChatId
            if phase == .active && activePlayerConfig == nil {
                repo.setActiveChat(chatId)
                startPolling()
            } else {
                repo.clearActiveChat(chatId)
                pollTask?.cancel()
            }
        }
        .onChange(of: activePlayerConfig != nil) { _, isPlaying in
            let chatId = currentChatId
            if isPlaying {
                repo.clearActiveChat(chatId)
                pollTask?.cancel()
            } else if scenePhase == .active {
                repo.setActiveChat(chatId)
                startPolling()
            }
        }
        .onAppear {
            let chatId = currentChatId
            if activePlayerConfig == nil && scenePhase == .active {
                repo.setActiveChat(chatId)
                startPolling()
            }
        }
        .onDisappear {
            let chatId = currentChatId
            repo.clearActiveChat(chatId)
            UserPresenceService.shared.clearTyping(chatId: chatId, peerUserId: peerUser.id)
            typingExpiryTask?.cancel()
            typingExpiryTask = nil
            pollTask?.cancel()
            pollTask = nil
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

        if isFromMe && message.type == .text {
            list.append(
                MessageContextAction(
                    id: "edit",
                    title: "Редактировать",
                    systemImage: "pencil"
                ) {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                        editingMessage = message
                        replyingMessage = nil
                        messageText = message.text ?? ""
                    }
                    isInputFocused = true
                }
            )
        }

        list.append(
            MessageContextAction(
                id: "delete",
                title: "Удалить у всех",
                systemImage: "trash",
                isDestructive: true
            ) {
                deleteMessage(message)
            }
        )

        return list
    }

    private func beginReply(to msg: ChatMessage) {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            replyingMessage = msg
            editingMessage = nil
        }
        isInputFocused = true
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

    private var messageStubs: [MessengerMessageStub] {
        messages.map { msg in
            MessengerMessageStub(
                id: msg.id,
                senderId: msg.senderId,
                timestampMs: msg.timestampMs,
                hasReactions: msg.reactions?.isEmpty == false,
                isPendingOrFailed: msg.deliveryStatus == .sending || msg.deliveryStatus == .failed
            )
        }
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            GeometryReader { geometry in
                let stubs = messageStubs
                ScrollView {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)

                        LazyVStack(spacing: 0) {
                            ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                                let isFromMe = message.senderId == currentUserId
                                let showMeta = MessengerGroupingPolicy.shouldShowMeta(at: index, in: stubs)
                                let showDate = MessengerGroupingPolicy.shouldShowDateSeparator(at: index, in: stubs)

                                if showDate {
                                    dateSeparatorPill(timestampMs: message.timestampMs)
                                }

                                PeakMessageBubbleView(
                                    message: message,
                                    peerUser: peerUser,
                                    isFromMe: isFromMe,
                                    showMeta: showMeta,
                                    allMessages: messages,
                                    myCurrentReaction: message.reactions?[currentUserId],
                                    contextActions: contextMenuActions(for: message, isFromMe: isFromMe),
                                    isHighlighted: highlightedMessageId == message.id,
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
                                        jumpToMessageId = targetId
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
                                .transition(
                                    .asymmetric(
                                        insertion: .move(edge: .bottom)
                                            .combined(with: .opacity)
                                            .combined(with: .scale(scale: 0.94, anchor: isFromMe ? .bottomTrailing : .bottomLeading)),
                                        removal: .opacity.combined(with: .scale(scale: 0.92))
                                    )
                                )
                                .id(message.id)
                            }
                        }
                    }
                    .frame(minHeight: geometry.size.height, alignment: .bottom)
                    .padding(.vertical, 8)
                }
                .defaultScrollAnchor(.bottom)
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .scrollEdgeEffectStyle(.soft, for: .all)
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, offset in
                    scrollOffset = offset
                }
                .onChange(of: messages.count) { oldCount, newCount in
                    if newCount > oldCount, let lastId = messages.last?.id {
                        withAnimation(.spring(duration: 0.34, bounce: 0.08)) {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: jumpToMessageId) { _, targetId in
                    guard let targetId else { return }
                    withAnimation(.spring(duration: 0.4, bounce: 0.12)) {
                        proxy.scrollTo(targetId, anchor: .center)
                    }
                    triggerHighlight(for: targetId)
                    jumpToMessageId = nil
                }
                .onChange(of: isInputFocused) { _, isFocused in
                    if isFocused, let lastId = messages.last?.id {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            withAnimation(.spring(duration: 0.34, bounce: 0.06)) {
                                proxy.scrollTo(lastId, anchor: .bottom)
                            }
                        }
                    }
                }
                .onAppear {
                    if let lastId = messages.last?.id {
                        proxy.scrollTo(lastId, anchor: .bottom)
                    }
                }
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

    private var hasTextToSending: Bool {
        !messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isMultilineInput: Bool {
        messageText.contains("\n") || messageText.count > 32
    }

    private var isExpandedInput: Bool {
        isMultilineInput || replyingMessage != nil || editingMessage != nil
    }

    private var inputBarCornerRadius: CGFloat {
        isExpandedInput ? 20 : 22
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

    private var inputBar: some View {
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
                    Image(systemName: "film")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .glassForeground()
                        .frame(width: 40, height: 40)
                        .contentShape(Circle())
                        .glassEffect(.regular.interactive(), in: Circle())
                }
                .buttonStyle(.glassPress)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
                .accessibilityLabel("Фильм или совместный выбор")
            }

            // Floating Glass Text Field Capsule / Morphing Box (Telegram-style inline reply/edit)
            VStack(alignment: .leading, spacing: isExpandedInput ? 8 : 4) {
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
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                                replyingMessage = nil
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(.secondary)
                                .padding(8)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 4)
                    .padding(.bottom, 6)
                    .transition(.asymmetric(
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
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                                editingMessage = nil
                                messageText = ""
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(.secondary)
                                .padding(8)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 4)
                    .padding(.bottom, 6)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .bottom)),
                        removal: .opacity.combined(with: .move(edge: .bottom))
                    ))
                }

                // 3. Text Input Field
                TextField("Сообщение", text: $messageText, axis: .vertical)
                    .font(.system(size: 16))
                    .foregroundColor(.primary)
                    .tint(colorScheme == .dark ? Color.white : Color.black)
                    .lineLimit(1...6)
                    .focused($isInputFocused)
                    .frame(minHeight: isExpandedInput ? 24 : 38)
            }
            .padding(.top, isExpandedInput ? 6 : 2)
            .padding(.bottom, isExpandedInput ? 8 : 2)
            .padding(.horizontal, 14)
            .glassEffect(
                .regular.interactive(),
                in: RoundedRectangle(cornerRadius: inputBarCornerRadius, style: .continuous)
            )
            .animation(.spring(response: 0.32, dampingFraction: 0.82), value: replyingMessage != nil)
            .animation(.spring(response: 0.32, dampingFraction: 0.82), value: editingMessage != nil)
            .animation(.easeInOut(duration: 0.2), value: isMultilineInput)

            // Telegram-style Animated Sliding/Popping Send Button
            if hasTextToSending {
                Button {
                    sendMessage()
                } label: {
                    Image(systemName: editingMessage != nil ? "checkmark" : "arrow.up")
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
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: replyingMessage != nil)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: editingMessage != nil)
    }

    // MARK: - Actions & Logic

    private func syncMessages(remoteList: [ChatMessage]) async {
        let filteredRemote = remoteList.filter { !repo.isMessageDeletedLocally($0.id) }
        let uid = currentUserId
        let chatId = currentChatId
        let now = Date()

        // Prune expired reaction overrides
        pendingReactionOverrides = pendingReactionOverrides.filter { $0.value.expiresAt > now }

        if let maxRemote = filteredRemote.map(\.timestampMs).max() {
            repo.updateMonotonicBaseline(with: maxRemote)
        }

        // 1. Сохраняем свежие оптимистичные сообщения (только если не удалены локально!)
        let pendingLocals = self.messages.filter { local in
            local.senderId == uid &&
            !repo.isMessageDeletedLocally(local.id) &&
            (local.deliveryStatus == .sending || local.deliveryStatus == .failed || repo.isMessageInOutbox(chatId: chatId, messageId: local.id)) &&
            !filteredRemote.contains(where: { $0.id == local.id })
        }

        // 2. Умное слияние реакций и статуса доставки (без отката свежих реакций)
        var mergedRemote: [ChatMessage] = []
        for remoteMsg in filteredRemote {
            var msg = remoteMsg
            if let localMsg = self.messages.first(where: { $0.id == remoteMsg.id }) {
                if msg.deliveryStatus == nil {
                    msg.deliveryStatus = localMsg.deliveryStatus ?? .sent
                }
            } else if msg.deliveryStatus == nil {
                msg.deliveryStatus = .sent
            }

            if let override = pendingReactionOverrides[msg.id] {
                if remoteMsg.reactions?[uid] == override.emoji {
                    // Server caught up — clear override
                    pendingReactionOverrides.removeValue(forKey: msg.id)
                } else {
                    msg.reactions = MessengerReactionPolicy.merged(
                        remote: remoteMsg.reactions,
                        hasPendingLocalOverride: true,
                        localEmoji: override.emoji,
                        userId: uid
                    )
                }
            }
            mergedRemote.append(msg)
        }

        var merged = mergedRemote
        merged.append(contentsOf: pendingLocals)
        let sortedMerged = merged.sorted(by: { $0.timestampMs < $1.timestampMs || ($0.timestampMs == $1.timestampMs && $0.id < $1.id) })

        if sortedMerged != self.messages {
            let hadMessages = !self.messages.isEmpty
            if hadMessages {
                withAnimation(.spring(duration: 0.32, bounce: 0.12)) {
                    self.messages = sortedMerged
                }
            } else {
                self.messages = sortedMerged
            }
        }

        await repo.markMessagesAsRead(chatId: chatId, peerUserId: peerUser.id, messages: sortedMerged)
    }

    private func loadMessages() async {
        let chatId = currentChatId
        let list = await repo.fetchMessages(chatId: chatId)
        await syncMessages(remoteList: list)
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled {
                let policy = NetworkMonitor.shared.adaptivePolicy
                let wsLive = SlooshRealtimeClient.shared.isConnected
                let intervalSeconds = wsLive
                    ? max(24.0, policy.messengerPollIntervalSeconds * 6.0)
                    : max(1.6, min(4.0, policy.messengerPollIntervalSeconds * 0.55))
                try? await Task.sleep(nanoseconds: UInt64(intervalSeconds * 1_000_000_000))
                if Task.isCancelled { break }
                guard NetworkMonitor.shared.isConnected else { continue }
                let chatId = currentChatId

                let list = await repo.fetchMessages(chatId: chatId)
                if Task.isCancelled { break }
                await syncMessages(remoteList: list)

                if !SlooshRealtimeClient.shared.isConnected {
                    async let fetchPresence = UserPresenceService.shared.fetchUserPresence(userId: peerUser.id)
                    async let fetchTyping = UserPresenceService.shared.isPeerTyping(chatId: chatId, peerUserId: peerUser.id)
                    let (presence, typing) = await (fetchPresence, fetchTyping)
                    if Task.isCancelled { break }
                    await MainActor.run {
                        if self.livePresence.isOnline != presence.isOnline || self.livePresence.lastSeenMs != presence.lastSeenMs || self.isPeerTyping != typing {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                self.livePresence = presence
                                self.isPeerTyping = typing
                            }
                        }
                    }
                }
            }
        }
    }

    private func sendMediaCard(_ media: MediaCardPayload) {
        let uid = currentUserId
        guard !uid.isEmpty else { return }
        let replyId = replyingMessage?.id
        let highestKnownTs = self.messages.map(\.timestampMs).max() ?? 0
        let monotonicTs = repo.generateMonotonicTimestamp(after: highestKnownTs)
        let msgId = "msg_\(monotonicTs)_\(UUID().uuidString.prefix(8).lowercased())"

        SlooshHaptics.send()

        let optimisticMessage = ChatMessage(
            id: msgId,
            senderId: uid,
            receiverId: peerUser.id,
            type: .media,
            text: nil,
            media: media,
            timestampMs: monotonicTs,
            replyToId: replyId,
            isRead: false,
            deliveryStatus: .sending
        )

        withAnimation(.spring(duration: 0.34, bounce: 0.16)) {
            replyingMessage = nil
            self.messages.append(optimisticMessage)
            self.messages.sort { $0.timestampMs < $1.timestampMs || ($0.timestampMs == $1.timestampMs && $0.id < $1.id) }
        }

        Task {
            _ = await repo.sendMessage(toPeerUser: peerUser, message: optimisticMessage)
        }
    }

    private func sendMessage() {
        let trimmed = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let chatId = currentChatId
        UserPresenceService.shared.clearTyping(chatId: chatId)

        SlooshHaptics.send()

        // Handle editing an existing message
        if let editing = editingMessage {
            editingMessage = nil
            messageText = ""
            isSending = false

            var updatedMsg = editing
            updatedMsg.text = trimmed
            updatedMsg.isEdited = true

            if let idx = self.messages.firstIndex(where: { $0.id == editing.id }) {
                self.messages[idx] = updatedMsg
            }

            Task {
                _ = await repo.editMessage(chatId: chatId, message: updatedMsg, peerUser: peerUser)
            }
            return
        }

        let replyId = replyingMessage?.id
        let uid = currentUserId
        let highestKnownTs = self.messages.map(\.timestampMs).max() ?? 0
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

        messageText = ""
        isSending = false

        // Добавляем на UI мгновенно с плавной нативной пружиной
        withAnimation(.spring(duration: 0.34, bounce: 0.16)) {
            replyingMessage = nil
            editingMessage = nil
            self.messages.append(optimisticMessage)
            self.messages.sort { $0.timestampMs < $1.timestampMs || ($0.timestampMs == $1.timestampMs && $0.id < $1.id) }
        }

        Task {
            _ = await repo.sendMessage(toPeerUser: peerUser, message: optimisticMessage)
        }
    }

    private func retryMessage(_ msg: ChatMessage) {
        let chatId = currentChatId
        let highestKnownTs = self.messages.map(\.timestampMs).max() ?? 0
        let newTs = repo.generateMonotonicTimestamp(after: highestKnownTs)

        var updatedMsg = msg
        updatedMsg.timestampMs = newTs
        updatedMsg.deliveryStatus = .sending

        if let idx = self.messages.firstIndex(where: { $0.id == msg.id }) {
            self.messages[idx] = updatedMsg
            self.messages.sort { $0.timestampMs < $1.timestampMs || ($0.timestampMs == $1.timestampMs && $0.id < $1.id) }
        }

        var diskMsgs = repo.loadMessagesFromDisk(chatId: chatId)
        if let idx = diskMsgs.firstIndex(where: { $0.id == msg.id }) {
            diskMsgs[idx] = updatedMsg
            diskMsgs.sort { $0.timestampMs < $1.timestampMs || ($0.timestampMs == $1.timestampMs && $0.id < $1.id) }
            repo.saveMessagesToDisk(diskMsgs, chatId: chatId)
        }

        Task {
            await repo.attemptPostMessage(chatId: chatId, message: updatedMsg, peerUser: peerUser)
        }
    }

    private func addReaction(_ emoji: String, to msg: ChatMessage) {
        let myId = currentUserId
        guard !myId.isEmpty else { return }
        SlooshHaptics.like()

        let updatedReactions = MessengerReactionPolicy.toggled(
            current: msg.reactions,
            userId: myId,
            emoji: emoji
        )
        let myResultEmoji = updatedReactions?[myId]
        pendingReactionOverrides[msg.id] = (emoji: myResultEmoji, expiresAt: Date().addingTimeInterval(8.0))

        // Preserve every field (watchParty, deliveryStatus, forwardedFromName, etc.)
        var updatedMsg = msg
        updatedMsg.reactions = updatedReactions

        if let idx = self.messages.firstIndex(where: { $0.id == msg.id }) {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                self.messages[idx] = updatedMsg
            }
        }

        let chatId = currentChatId
        Task {
            _ = await repo.toggleChatMessageReaction(chatId: chatId, messageId: msg.id, emoji: emoji)
        }
    }

    private func deleteMessage(_ msg: ChatMessage) {
        SlooshHaptics.destructive()
        repo.markMessageAsDeletedLocally(msg.id)
        withAnimation(.easeInOut(duration: 0.22)) {
            self.messages.removeAll(where: { $0.id == msg.id })
        }
        let chatId = currentChatId
        repo.saveMessagesToDisk(self.messages, chatId: chatId)
        Task {
            await repo.deleteMessage(chatId: chatId, messageId: msg.id, peerUser: peerUser)
        }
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
    let allMessages: [ChatMessage]
    let isHighlighted: Bool
    let isPreview: Bool
    let onOpenMovie: (String) -> Void
    let onPlayDirectly: (MediaCardPayload) -> Void
    let onJumpToMessage: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var outgoingTextColor: Color {
        colorScheme == .dark ? .white : .primary
    }

    private var outgoingMetaColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.68) : .secondary
    }

    private var repliedMessage: ChatMessage? {
        if let replyToId = message.replyToId {
            return allMessages.first(where: { $0.id == replyToId })
        }
        return nil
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

    var body: some View {
        Group {
            if message.type == .watchParty, let party = message.watchParty {
                VStack(alignment: isFromMe ? .trailing : .leading, spacing: 4) {
                    forwardedBadge
                        .padding(.horizontal, 4)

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
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    forwardedBadge

                    // Replied Message Quote (tap jumps smoothly to original message)
                    if let replied = repliedMessage {
                        HStack(spacing: 8) {
                            Capsule()
                                .fill(colorScheme == .dark ? Color.white.opacity(0.85) : Color.black.opacity(0.75))
                                .frame(width: 2.5)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(repliedAuthorTitle)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(isFromMe ? outgoingTextColor : .primary)
                                    .lineLimit(1)
                                Text(repliedPreviewText(replied))
                                    .font(.system(size: 13, weight: .regular))
                                    .foregroundColor(isFromMe ? outgoingMetaColor : .secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard !isPreview else { return }
                            onJumpToMessage(replied.id)
                        }
                    }

                    // Text content
                    if let text = message.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(text)
                            .font(.system(size: 16))
                            .foregroundColor(isFromMe ? outgoingTextColor : .primary)
                    }
                }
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
        .scaleEffect(isHighlighted ? 1.02 : 1.0)
        .animation(.spring(duration: 0.28, bounce: 0.25), value: isHighlighted)
    }
}

// MARK: - Peak Message Bubble View (Native iOS 26 Context Menu + Palette Reactions + Meta)

private struct PeakMessageBubbleView: View {
    let message: ChatMessage
    let peerUser: SlooshUser
    let isFromMe: Bool
    let showMeta: Bool
    let allMessages: [ChatMessage]
    let myCurrentReaction: String?
    let contextActions: [MessageContextAction]
    let isHighlighted: Bool
    let onOpenMovie: (String) -> Void
    let onPlayDirectly: (MediaCardPayload) -> Void
    let onJumpToMessage: (String) -> Void
    let onReact: (String, ChatMessage) -> Void
    let onRetry: ((ChatMessage) -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    private var outgoingMetaColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.65) : .secondary
    }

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
                            .transition(.scale(scale: 0.01, anchor: isFromMe ? .bottomTrailing : .bottomLeading).combined(with: .opacity))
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
            allMessages: allMessages,
            isHighlighted: isHighlighted,
            isPreview: false,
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
                .font(.system(size: 11))
                .foregroundColor(isFromMe ? outgoingMetaColor : .secondary)

            if isFromMe {
                switch message.deliveryStatus {
                case .sending:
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
                            Text("Повторить")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.red)
                        }
                    }
                    .buttonStyle(.plain)
                case .sent, .none:
                    Image(systemName: message.isRead == true ? "checkmark.circle.fill" : "checkmark.circle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(message.isRead == true ? outgoingReadCheckmarkColor : outgoingMetaColor)
                        .contentTransition(.symbolEffect(.replace))
                }
            }

            if message.isEdited == true {
                Text("изм.")
                    .font(.system(size: 11))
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
                .transition(.scale(scale: 0.01, anchor: .center).combined(with: .opacity))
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
