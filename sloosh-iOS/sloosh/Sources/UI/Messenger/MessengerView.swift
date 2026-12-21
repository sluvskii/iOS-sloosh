import SwiftUI
import Combine

// Observe connection transitions only. Socket clock ticks and network metrics
// should never invalidate the timeline.
@MainActor
final class MessengerConnectionMonitor: ObservableObject {
    static let shared = MessengerConnectionMonitor()
    @Published private(set) var state: MessengerConnection
    @Published private(set) var delayed = false
    @Published private(set) var showingReconnect = false
    var displayState: MessengerConnection { state == .reconnecting && !showingReconnect ? .live : state }
    private var delayTask: Task<Void, Never>?
    private var stateSubscription: AnyCancellable?

    private init() {
        let network = NetworkMonitor.shared
        let socket = SlooshRealtimeClient.shared
        state = MessengerConnection(network: network.isConnected, socket: socket.isConnected)
        network.$isConnected.combineLatest(socket.$isConnected)
            .map { MessengerConnection(network: $0.0, socket: $0.1) }
            .removeDuplicates()
            .assign(to: &$state)

        stateSubscription = $state.removeDuplicates().sink { [weak self] next in
            guard let self else { return }
            self.delayTask?.cancel()
            self.delayed = false
            self.showingReconnect = false
            guard next == .reconnecting else { return }
            self.delayTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                self?.showingReconnect = true
                try? await Task.sleep(for: .milliseconds(5500))
                guard !Task.isCancelled, let self, self.state == .reconnecting else { return }
                self.delayed = true
            }
        }
    }
}

private struct TypingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { tick in
            let time = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2)
            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { index in
                    let phase = (time - Double(index) * 0.14) / 1.2
                    let pulse = reduceMotion ? 0 : max(0, sin(phase * 2 * Double.pi))
                    Circle()
                        .frame(width: 3.5, height: 3.5)
                        .opacity(reduceMotion ? 1 : 0.42 + 0.58 * pulse)
                        .offset(y: 1 - CGFloat(pulse) * 3)
                }
            }
        }
        .frame(width: 15, height: 10)
        .accessibilityHidden(true)
    }
}

struct MessengerTypingLabel: View {
    var body: some View {
        HStack(spacing: 4) {
            Text("печатает")
            TypingDots()
        }
        .lineLimit(1)
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
    }
}

struct MessengerConnectionLabel: View {
    let state: MessengerConnection
    @ObservedObject private var monitor = MessengerConnectionMonitor.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let caption = state.caption {
            let limited = state == .reconnecting && monitor.delayed
            HStack(spacing: 5) {
                if state == .offline {
                    Image(systemName: "wifi.slash")
                        .imageScale(.small)
                        .accessibilityHidden(true)
                } else if !limited && !reduceMotion {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(Color.secondary)
                        .frame(width: 12, height: 12)
                        .accessibilityHidden(true)
                }
                Text(limited ? "Обновления с задержкой" : caption)
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityElement(children: .combine)
        }
    }
}

/// Hosted in the Chats tab or pushed from the feed when Moments is enabled.
public struct MessengerView: View {
    @ObservedObject private var repo = MessengerRepository.shared
    @ObservedObject private var authRepo = AuthRepository.shared
    @ObservedObject private var deepLinkManager = DeepLinkManager.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var searchQuery = ""
    @ObservedObject private var connection = MessengerConnectionMonitor.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private enum Route: Hashable {
        case chat(SlooshUser)
        case channel(ChannelModel)
    }
    @State private var route: Route?
    @State private var deferredRoute: Route?
    @State private var pendingPeerUser: SlooshUser?
    @State private var showAuthSheet = false
    @State private var showNewChatSheet = false
    @State private var peerToDelete: SlooshUser?
    @State private var showDeleteChatConfirm = false
    @State private var foundUsers: [SlooshUser] = []
    @State private var isSearching = false

    public init() {}

    private var query: MessengerSearchQuery { MessengerSearchQuery(searchQuery) }

    private var filteredConversations: [ChatConversation] {
        repo.conversations.filter {
            query.matches(name: $0.peerUser.displayTitle, tag: $0.peerUser.displayTag, message: $0.lastMessageText)
        }.sorted { lhs, rhs in
            if lhs.updatedAtMs == rhs.updatedAtMs { return lhs.id < rhs.id }
            return lhs.updatedAtMs > rhs.updatedAtMs
        }
    }

    // An existing conversation is already a search result: don't show it twice.
    private var newPeople: [SlooshUser] {
        let visibleIds = Set(filteredConversations.map { $0.peerUser.id })
        return foundUsers.filter { !visibleIds.contains($0.id) }
    }

    public var body: some View {
        ZStack {
            (colorScheme == .dark ? Color.black : Color(UIColor.systemBackground)).ignoresSafeArea()
            if !authRepo.isAuthenticated {
                AppEmptyStateView(
                    icon: "bubble.left.and.bubble.right",
                    title: "Сообщения для своих",
                    description: "Войдите, чтобы переписываться и делиться фильмами.",
                    action: .init(label: "Войти в аккаунт", handler: { showAuthSheet = true })
                )
            } else {
                conversationList
                    .searchable(text: $searchQuery, prompt: "Имя, @тег или последнее сообщение")
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    ToolbarScreenTitle("Чаты")
                    if authRepo.isAuthenticated {
                        if repo.listState == .failed && connection.state != .offline && !repo.conversations.isEmpty {
                            Text("Не удалось обновить чаты")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            MessengerConnectionLabel(state: connection.displayState)
                                .frame(minHeight: 16)
                        }
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: connection.state)
            }

            if authRepo.isAuthenticated {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showNewChatSheet = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .foregroundStyle(.primary)
                            .glassForeground()
                    }
                    .tint(.primary)
                    .accessibilityLabel("Новое сообщение")
                }
            }
        }
        .navigationDestination(item: $route) { destination in
            switch destination {
            case .chat(let peer): ChatDetailView(peerUser: peer).id(peer.id)
            case .channel(let channel): ChannelDetailView(channel: channel).id(channel.id)
            }
        }
        .sheet(isPresented: $showNewChatSheet, onDismiss: {
            if let deferredRoute { route = deferredRoute }
            else if let peer = pendingPeerUser { route = .chat(peer) }
            pendingPeerUser = nil
            deferredRoute = nil
        }) {
            NewChatSheet { pendingPeerUser = $0 }
        }
        .fullScreenCover(isPresented: $showAuthSheet) { AuthView() }
        .confirmationDialog(
            "Удалить чат с \(peerToDelete?.displayTitle ?? "")?",
            isPresented: $showDeleteChatConfirm,
            titleVisibility: .visible
        ) {
            Button("Удалить чат", role: .destructive) {
                if let peer = peerToDelete {
                    let chatId = repo.getOrCreateChatId(peerUserId: peer.id)
                    Task {
                        if !(await repo.deleteConfirmedConversation(chatId: chatId, peerUserId: peer.id)) {
                            ToastManager.shared.show(title: "Удаление чата не подтверждено", icon: "exclamationmark.circle")
                        }
                    }
                }
                peerToDelete = nil
            }
            Button("Отмена", role: .cancel) { peerToDelete = nil }
        } message: {
            Text("Чат и история сообщений будут удалены у вас и у собеседника. Это действие нельзя отменить.")
        }
        .task(id: authRepo.currentUser?.id) {
            guard authRepo.isAuthenticated else { return }
            SlooshRealtimeClient.shared.connectIfNeeded()
            async let profile: Void = repo.syncCurrentUserProfile()
            await repo.fetchConversations()
            _ = await profile
        }
        .autoRetryOnReconnect(when: authRepo.isAuthenticated) {
            await repo.fetchConversations()
            _ = await repo.fetchSubscribedChannels()
        }
        .task(id: query.text) { await searchPeople() }
        .onAppear {
            guard deepLinkManager.targetChatPeer != nil || deepLinkManager.targetChannel != nil else { return }
            consumeMessengerDeepLinkIfNeeded()
        }
        .onChange(of: deepLinkManager.targetChatPeer) { _, _ in
            consumeMessengerDeepLinkIfNeeded()
        }
        .onChange(of: deepLinkManager.targetChannel) { _, _ in
            consumeMessengerDeepLinkIfNeeded()
        }
        .onChange(of: authRepo.currentUser?.id) { _, _ in
            searchQuery = ""
            foundUsers = []
            pendingPeerUser = nil
            route = nil
            deferredRoute = nil
            showNewChatSheet = false
        }
        .fullWidthSwipeBack()
        .tint(.primary)
    }

    private var conversationList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if isSearching {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Поиск пользователей…").font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(16)
                }

                if !query.isEmpty && !filteredConversations.isEmpty {
                    sectionTitle("Чаты")
                }
                ForEach(filteredConversations) { chat in
                    Button { route = .chat(chat.peerUser) } label: {
                        MessengerConversationRow(chat: chat, connected: connection.state != .offline).equatable()
                    }
                    .buttonStyle(PeakPressButtonStyle())
                    .contextMenu {
                        Button("Скрыть у себя", systemImage: "eye.slash") {
                            Task {
                                if !(await repo.hideConversation(chatId: chat.chatId, peerUserId: chat.peerUser.id)) {
                                    ToastManager.shared.show(title: "Не удалось скрыть чат", icon: "exclamationmark.circle")
                                }
                            }
                        }
                        Button(role: .destructive) {
                            peerToDelete = chat.peerUser
                            showDeleteChatConfirm = true
                        } label: {
                            Label("Удалить чат у обоих", systemImage: "trash")
                        }
                        .tint(.red)
                    }
                    PeakDivider().padding(.leading, 86)
                }

                if !query.isEmpty && !newPeople.isEmpty {
                    sectionTitle("Пользователи")
                    ForEach(newPeople) { user in
                        Button { route = .chat(user) } label: { MessengerUserRow(user: user) }
                            .buttonStyle(PeakPressButtonStyle())
                        PeakDivider().padding(.leading, 86)
                    }
                }
            }
            .padding(.top, 8)
            .animation(reduceMotion || !query.isEmpty ? nil : .smooth(duration: 0.24), value: filteredConversations.map(\.id))
        }
        .overlay {
            if query.isEmpty && repo.conversations.isEmpty {
                if connection.state == .offline {
                    AppEmptyStateView(
                        icon: "wifi.slash", title: "Нет сети",
                        description: "Чаты появятся, когда соединение восстановится."
                    )
                } else if repo.listState == .failed {
                    AppEmptyStateView(
                        icon: "exclamationmark.bubble", title: "Не удалось загрузить чаты",
                        description: "Проверьте соединение и попробуйте ещё раз.",
                        action: .init(label: "Повторить", handler: {
                            Task { await repo.retryConversations() }
                        })
                    )
                } else if repo.listState == .loading || repo.listState == .idle {
                    ProgressView("Загрузка чатов…")
                } else {
                    AppEmptyStateView(
                        icon: "bubble.left.and.bubble.right",
                        title: "Пока нет сообщений",
                        description: "Найдите собеседника по имени или @тегу и отправьте первое сообщение.",
                        action: .init(label: "Написать сообщение", handler: { showNewChatSheet = true })
                    )
                }
            } else if !query.isEmpty && !isSearching && filteredConversations.isEmpty && newPeople.isEmpty {
                AppEmptyStateView(
                    icon: "magnifyingglass", title: "Ничего не найдено",
                    description: "Попробуйте другое имя, @тег или текст сообщения."
                )
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .refreshable { await repo.fetchConversations() }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 6)
    }

    @MainActor
    private func consumeMessengerDeepLinkIfNeeded() {
        guard authRepo.isAuthenticated else { return }

        let next: Route
        if let peer = deepLinkManager.targetChatPeer {
            deepLinkManager.clearChatTarget()
            next = .chat(peer)
        } else if let channel = deepLinkManager.targetChannel {
            deepLinkManager.clearChannelTarget()
            next = .channel(channel)
        } else { return }
        pendingPeerUser = nil
        if showNewChatSheet || deferredRoute != nil {
            deferredRoute = next
            showNewChatSheet = false
        } else { route = next }
    }

    @MainActor
    private func searchPeople() async {
        let requestedQuery = query
        let userId = authRepo.currentUser?.id
        foundUsers = []
        isSearching = !requestedQuery.isEmpty && authRepo.isAuthenticated
        guard isSearching else { return }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        let results = await repo.searchUsers(query: requestedQuery.text, publishResults: false)
        guard !Task.isCancelled, query == requestedQuery, authRepo.currentUser?.id == userId else { return }
        foundUsers = results
        isSearching = false
    }
}

// MARK: - Conversation row

private struct MessengerConversationRow: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.chat == rhs.chat && lhs.connected == rhs.connected
    }

    let chat: ChatConversation
    let connected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var online: Bool?
    @State private var typing = false

    var body: some View {
        let isLiveOnline = online ?? chat.peerUser.isCurrentlyOnline
        let liveTyping = connected && typing

        HStack(spacing: 14) {
            SlooshAvatarView(
                avatarSource: chat.peerUser.avatarUrl,
                fallbackText: chat.peerUser.displayTitle,
                size: 56,
                isChannel: false,
                showOnline: true,
                isOnline: connected && isLiveOnline
            )

            // Content
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(chat.peerUser.displayTitle)
                        .font(.body.bold())
                        .foregroundColor(.primary)
                        .lineLimit(1)

                    Spacer()

                    Text(formatTime(ms: chat.updatedAtMs))
                        .font(.system(size: 13))
                        .foregroundColor(chat.unreadCount > 0 ? .primary : .secondary)
                }

                HStack(alignment: .bottom) {
                    Group {
                        if liveTyping {
                            MessengerTypingLabel()
                        } else {
                            Text(chat.lastMessageText)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .font(.subheadline)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: liveTyping)

                    Spacer()

                    if chat.unreadCount > 0 {
                        Text("\(chat.unreadCount)")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Color(UIColor.systemBackground))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.primary))
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onReceive(UserPresenceService.shared.$presenceCache
            .map { $0[chat.peerUser.id]?.isOnline }.removeDuplicates()) { value in
                if online != value { online = value }
            }
        .onReceive(UserPresenceService.shared.$wsTypingState
            .map { state in
                guard let entry = state["\(chat.chatId)|\(chat.peerUser.id)"] else { return false }
                return entry.isTyping && entry.expiresAt > Date()
            }.removeDuplicates()) { value in
                if typing != value { typing = value }
            }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM"
        return formatter
    }()

    private func formatTime(ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        if Calendar.current.isDateInToday(date) {
            return Self.timeFormatter.string(from: date)
        } else {
            return Self.dateFormatter.string(from: date)
        }
    }
}

// MARK: - User search row

private struct MessengerUserRow: View {
    let user: SlooshUser

    var body: some View {
        HStack(spacing: 14) {
            SlooshAvatarView(user: user, size: 56, showOnline: true)

            VStack(alignment: .leading, spacing: 3) {
                Text(user.displayTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.primary)

                if !user.displayTag.isEmpty {
                    Text(user.displayTag)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.secondary)
                } else {
                    Text("Пользователь sloosh")
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.secondary.opacity(0.5))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

// MARK: - Reusable Peak Components

public struct PeakAvatarView: View {
    public let user: SlooshUser
    public let size: CGFloat
    public var showOnline: Bool = false

    public init(user: SlooshUser, size: CGFloat, showOnline: Bool = false) {
        self.user = user
        self.size = size
        self.showOnline = showOnline
    }

    public var body: some View {
        SlooshAvatarView(user: user, size: size, showOnline: showOnline)
    }
}

public struct PeakPressButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .opacity(configuration.isPressed ? 0.8 : 1.0)
            .animation(.spring(duration: 0.2, bounce: 0.3), value: configuration.isPressed)
    }
}

public struct PeakDivider: View {
    public init() {}
    public var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(height: 0.5)
    }
}

// MARK: - New message

private struct NewChatSheet: View {
    let onSelectUser: (SlooshUser) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var repo = MessengerRepository.shared
    @State private var searchText = ""
    @State private var results: [SlooshUser] = []
    @State private var isSearching = false
    @State private var scrollOffset: CGFloat = 0

    private var query: MessengerSearchQuery { MessengerSearchQuery(searchText) }

    private var displayedUsers: [SlooshUser] {
        if !query.isEmpty { return results }
        // Only actual recent conversations, never a random cached user directory.
        return repo.conversations.sorted { $0.updatedAtMs > $1.updatedAtMs }.map(\.peerUser)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.clear.ignoresSafeArea()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if isSearching { ProgressView().padding(16) }
                        if query.isEmpty && !displayedUsers.isEmpty {
                            Text("Недавние собеседники")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(16)
                        }
                        ForEach(displayedUsers) { user in
                            Button {
                                onSelectUser(user)
                                dismiss()
                            } label: { MessengerUserRow(user: user) }
                                .buttonStyle(PeakPressButtonStyle())
                            PeakDivider().padding(.leading, 86)
                        }
                    }
                }
                .overlay {
                    if displayedUsers.isEmpty && !isSearching {
                        AppEmptyStateView(
                            icon: query.isEmpty ? "square.and.pencil" : "magnifyingglass",
                            title: query.isEmpty ? "Кому напишем?" : "Пользователь не найден",
                            description: query.isEmpty ? "Введите имя или @тег в поиске." : "Проверьте имя или @тег и попробуйте ещё раз."
                        )
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .scrollEdgeEffectStyle(.soft, for: .all)
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Имя или @тег")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundStyle(.primary)
                            .glassForeground()
                    }
                    .tint(.primary)
                    .accessibilityLabel("Закрыть")
                }

                ToolbarItem(placement: .principal) {
                    ToolbarScreenTitle("Новое сообщение")
                }
            }
        }
        .task(id: query.text) { await searchPeople() }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground { Color.clear.glassEffect(in: .rect) }
        .tint(.primary)
    }

    @MainActor
    private func searchPeople() async {
        let requestedQuery = query
        let userId = AuthRepository.shared.currentUser?.id
        results = []
        isSearching = !requestedQuery.isEmpty
        guard isSearching else { return }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        let users = await repo.searchUsers(query: requestedQuery.text, publishResults: false)
        guard !Task.isCancelled, query == requestedQuery, AuthRepository.shared.currentUser?.id == userId else { return }
        results = users
        isSearching = false
    }
}
