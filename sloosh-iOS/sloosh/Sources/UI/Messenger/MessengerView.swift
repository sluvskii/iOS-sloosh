import SwiftUI
import UIKit
import Combine

extension MessengerCategory: ToolbarMenuOption {
    var menuTitle: String { title }
    var menuIcon: String { icon }
}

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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var connection = MessengerConnectionMonitor.shared

    private enum Route: Hashable {
        case chat(SlooshUser)
        case channel(ChannelModel)
    }

    private enum MessengerSheetDestination: Identifiable {
        case newChat
        case createChannel

        var id: String {
            switch self {
            case .newChat: return "newChat"
            case .createChannel: return "createChannel"
            }
        }
    }

    private enum MessengerConfirmAction: Identifiable {
        case deleteChat(SlooshUser)
        case deleteChannel(ChannelModel)
        case leaveChannel(ChannelModel)

        var id: String {
            switch self {
            case .deleteChat(let peer): return "deleteChat_\(peer.id)"
            case .deleteChannel(let ch): return "deleteChannel_\(ch.id)"
            case .leaveChannel(let ch): return "leaveChannel_\(ch.id)"
            }
        }
    }

    private static let categoryDefaultsKey = "sloosh_messenger_selected_category"

    @State private var selectedCategory: MessengerCategory = {
        if let raw = UserDefaults.standard.string(forKey: Self.categoryDefaultsKey),
           let stored = MessengerCategory(rawValue: raw) {
            return stored
        }
        return .all
    }()
    @State private var requestedCategory: MessengerCategory? = nil
    @State private var headerCategory: MessengerCategory? = nil
    @State private var metrics = HorizontalGalleryMetricsBox<MessengerCategory>()
    @State private var viewportWidth: CGFloat = HorizontalGalleryScrollMetrics.portraitScreenWidth
    @State private var viewportHeight: CGFloat = max(320, HorizontalGalleryScrollMetrics.portraitScreenHeight - 190)

    @State private var searchQuery = ""
    @State private var route: Route?
    @State private var deferredRoute: Route?
    @State private var pendingPeerUser: SlooshUser?
    @State private var showAuthSheet = false
    @State private var activeSheet: MessengerSheetDestination? = nil
    @State private var pendingConfirmAction: MessengerConfirmAction? = nil
    @State private var foundUsers: [SlooshUser] = []
    @State private var foundChannels: [ChannelModel] = []
    @State private var isSearching = false
    @State private var subscribingChannelIds: Set<String> = []

    public init() {}

    private var query: MessengerSearchQuery { MessengerSearchQuery(searchQuery) }

    private var headerSubtitle: String? {
        guard authRepo.isAuthenticated else { return nil }
        if connection.displayState == .offline { return "Нет сети" }
        if repo.listState == .failed && !repo.conversations.isEmpty { return "Не удалось обновить" }
        if connection.displayState == .reconnecting {
            return connection.delayed ? "Обновления с задержкой" : "Подключение"
        }
        return nil
    }

    private var filteredConversations: [ChatConversation] {
        repo.conversations.filter {
            query.matches(name: $0.peerUser.displayTitle, tag: $0.peerUser.displayTag, message: $0.lastMessageText)
        }.sorted { lhs, rhs in
            if lhs.updatedAtMs == rhs.updatedAtMs { return lhs.id < rhs.id }
            return lhs.updatedAtMs > rhs.updatedAtMs
        }
    }

    private var filteredSubscribedChannels: [ChannelModel] {
        repo.subscribedChannels.filter {
            query.matches(name: $0.name, tag: $0.displayTag, message: $0.lastPostText ?? $0.description)
        }.sorted { lhs, rhs in
            let lTs = lhs.lastPostTimestampMs ?? lhs.updatedAtMs
            let rTs = rhs.lastPostTimestampMs ?? rhs.updatedAtMs
            if lTs != rTs { return lTs > rTs }
            return lhs.id < rhs.id
        }
    }

    private var discoverableChannels: [ChannelModel] {
        let subscribedIds = Set(repo.subscribedChannels.map(\.id))
        let base = repo.publicChannels.filter { $0.isPublic && !subscribedIds.contains($0.id) }
        if query.isEmpty {
            return base.sorted { $0.subscriberCount > $1.subscriberCount }
        }
        var pool = Dictionary(uniqueKeysWithValues: base.map { ($0.id, $0) })
        for ch in foundChannels where !subscribedIds.contains(ch.id) {
            pool[ch.id] = ch
        }
        return pool.values
            .filter { query.matches(name: $0.name, tag: $0.displayTag, message: $0.description) }
            .sorted { $0.subscriberCount > $1.subscriberCount }
    }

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
                    description: "Войдите, чтобы переписываться, читать каналы и делиться фильмами.",
                    action: .init(label: "Войти в аккаунт", handler: { showAuthSheet = true })
                )
            } else {
                mainFeed
                    .searchable(text: $searchQuery, prompt: searchPrompt)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if authRepo.isAuthenticated {
                    let displayedCategory = headerCategory ?? selectedCategory
                    ToolbarSectionMenu(
                        options: MessengerCategory.allCases,
                        selection: selectedCategory,
                        displayedOption: displayedCategory,
                        counts: repo.categoryUnreadCounts(),
                        style: .prominentOption(subtitle: headerSubtitle),
                        accessibilityLabelText: "Раздел: \(displayedCategory.title)"
                    ) { category in
                        requestedCategory = category
                    }
                } else {
                    ToolbarScreenTitle("Чаты")
                }
            }
            .sharedBackgroundVisibility(.hidden)

            if authRepo.isAuthenticated {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            activeSheet = .newChat
                        } label: {
                            Label("Новое сообщение", systemImage: "square.and.pencil")
                        }

                        Button {
                            activeSheet = .createChannel
                        } label: {
                            Label("Создать канал", systemImage: "megaphone")
                        }
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .foregroundStyle(.primary)
                            .glassForeground()
                    }
                    .tint(.primary)
                    .accessibilityLabel("Новое сообщение или канал")
                }
            }
        }
        .navigationDestination(item: $route) { destination in
            switch destination {
            case .chat(let peer): ChatDetailView(peerUser: peer).id(peer.id)
            case .channel(let channel): ChannelDetailView(channel: channel).id(channel.id)
            }
        }
        .sheet(item: $activeSheet, onDismiss: {
            if let deferredRoute { route = deferredRoute }
            else if let peer = pendingPeerUser { route = .chat(peer) }
            pendingPeerUser = nil
            deferredRoute = nil
        }) { sheet in
            switch sheet {
            case .newChat:
                NewChatSheet { pendingPeerUser = $0 }
            case .createChannel:
                ChannelEditorSheet(mode: .create { created in
                    deferredRoute = .channel(created)
                })
            }
        }
        .fullScreenCover(isPresented: $showAuthSheet) { AuthView() }
        .confirmationDialog(
            confirmDialogTitle,
            isPresented: Binding(
                get: { pendingConfirmAction != nil },
                set: { if !$0 { pendingConfirmAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let action = pendingConfirmAction {
                switch action {
                case .deleteChat(let peer):
                    Button("Удалить чат", role: .destructive) {
                        let chatId = repo.getOrCreateChatId(peerUserId: peer.id)
                        Task {
                            if !(await repo.deleteConfirmedConversation(chatId: chatId, peerUserId: peer.id)) {
                                ToastManager.shared.show(title: "Удаление чата не подтверждено", icon: "exclamationmark.circle")
                            }
                        }
                        pendingConfirmAction = nil
                    }
                case .deleteChannel(let channel):
                    Button("Удалить канал", role: .destructive) {
                        Task {
                            if await repo.deleteChannel(channelId: channel.id) {
                                SlooshHaptics.destructive()
                            } else {
                                SlooshHaptics.error()
                                ToastManager.shared.show(title: "Не удалось удалить канал", icon: "exclamationmark.circle")
                            }
                        }
                        pendingConfirmAction = nil
                    }
                case .leaveChannel(let channel):
                    Button("Покинуть канал", role: .destructive) {
                        Task {
                            if !(await repo.unsubscribeFromChannel(channelId: channel.id)) {
                                SlooshHaptics.error()
                                ToastManager.shared.show(title: "Не удалось покинуть канал", icon: "exclamationmark.circle")
                            }
                        }
                        pendingConfirmAction = nil
                    }
                }
            }
            Button("Отмена", role: .cancel) { pendingConfirmAction = nil }
        } message: {
            if let action = pendingConfirmAction {
                switch action {
                case .deleteChat:
                    Text("Чат и история сообщений будут удалены у вас и у собеседника. Это действие нельзя отменить.")
                case .deleteChannel:
                    Text("Все посты и подписчики канала будут удалены без возможности восстановления.")
                case .leaveChannel:
                    Text("Вы перестанете получать публикации этого канала.")
                }
            }
        }
        .onChange(of: selectedCategory) { _, next in
            headerCategory = nil
            UserDefaults.standard.set(next.rawValue, forKey: Self.categoryDefaultsKey)
        }
        .task(id: authRepo.currentUser?.id) {
            guard authRepo.isAuthenticated else { return }
            SlooshRealtimeClient.shared.connectIfNeeded()
            async let profile: Void = repo.syncCurrentUserProfile()
            async let chats: Void = repo.fetchConversations()
            async let channels = repo.fetchSubscribedChannels()
            _ = await (profile, chats, channels)
        }
        .autoRetryOnReconnect(when: authRepo.isAuthenticated) {
            await repo.fetchConversations()
            _ = await repo.fetchSubscribedChannels()
        }
        .task(id: "\(selectedCategory.rawValue):\(query.text)") { await performSearch() }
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
            foundChannels = []
            pendingPeerUser = nil
            route = nil
            deferredRoute = nil
            activeSheet = nil
            pendingConfirmAction = nil
        }
        .fullWidthSwipeBack()
        .tint(.primary)
    }

    private var searchPrompt: String {
        switch selectedCategory {
        case .all: return "Чаты, каналы, @тег или люди"
        case .direct: return "Имя, @тег или сообщение"
        case .channels: return "Название или @тег канала"
        }
    }

    private var confirmDialogTitle: String {
        guard let action = pendingConfirmAction else { return "" }
        switch action {
        case .deleteChat(let peer): return "Удалить чат с \(peer.displayTitle)?"
        case .deleteChannel(let ch): return "Удалить канал «\(ch.name)»?"
        case .leaveChannel(let ch): return "Покинуть канал «\(ch.name)»?"
        }
    }

    // MARK: - Main Feed with Horizontal Category Swipes (matching HomeView)

    private var mainFeed: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                Color.clear.frame(height: 0).id("messenger-scroll-top")

                if !query.isEmpty {
                    searchResultsList
                        .padding(.top, 8)
                } else {
                    MessengerCategoryStageView(
                        selectedCategory: $selectedCategory,
                        requestedCategory: $requestedCategory,
                        headerCategory: $headerCategory,
                        metrics: metrics,
                        swipe: metrics.swipe,
                        scrollProxy: scrollProxy,
                        pageWidth: viewportWidth,
                        emptyStateHeight: max(280, viewportHeight - 24),
                        pageContent: { category in
                            categoryPageContent(for: category)
                        }
                    )
                    .padding(.top, 8)
                    .padding(.bottom, 16)
                }
            }
            .onScrollGeometryChange(for: HorizontalGalleryScrollMetrics.self) { geometry in
                HorizontalGalleryScrollMetrics.from(geometry)
            } action: { _, newMetrics in
                guard metrics.apply(newMetrics) else { return }
                if abs(viewportWidth - newMetrics.width) > 1 {
                    viewportWidth = newMetrics.width
                }
                if abs(viewportHeight - newMetrics.viewportHeight) > 1 {
                    viewportHeight = newMetrics.viewportHeight
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .refreshable {
                async let chats: Void = repo.fetchConversations()
                async let channels = repo.fetchSubscribedChannels()
                _ = await (chats, channels)
            }
        }
    }

    @ViewBuilder
    private func categoryPageContent(for category: MessengerCategory) -> some View {
        let items = feedItems(for: category)
        let discovery = (category == .channels || (category == .all && repo.subscribedChannels.isEmpty))
            ? discoverableChannels
            : []

        LazyVStack(spacing: 0) {
            if items.isEmpty && discovery.isEmpty {
                emptyState(for: category)
                    .frame(minHeight: max(280, viewportHeight - 60))
            } else {
                ForEach(items) { item in
                    switch item {
                    case .directChat(let chat):
                        directChatRowButton(chat)
                        PeakDivider().padding(.leading, 86)
                    case .channel(let channel):
                        channelRowButton(channel, isSubscribed: true)
                        PeakDivider().padding(.leading, 86)
                    }
                }

                if !discovery.isEmpty {
                    sectionTitle(category == .channels ? "Открытые каналы" : "Популярные каналы")
                    ForEach(discovery) { channel in
                        channelRowButton(channel, isSubscribed: false)
                        PeakDivider().padding(.leading, 86)
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: items.map(\.id))
    }

    private func feedItems(for category: MessengerCategory) -> [MessengerFeedItem] {
        var map: [String: MessengerFeedItem] = [:]
        var stubs: [ChannelPolicy.FeedStub] = []

        if category == .all || category == .direct {
            for chat in repo.conversations {
                let item = MessengerFeedItem.directChat(chat)
                map[item.id] = item
                stubs.append(ChannelPolicy.FeedStub(id: item.id, isChannel: false, timestampMs: item.timestampMs))
            }
        }
        if category == .all || category == .channels {
            for channel in repo.subscribedChannels {
                let item = MessengerFeedItem.channel(channel)
                map[item.id] = item
                stubs.append(ChannelPolicy.FeedStub(id: item.id, isChannel: true, timestampMs: item.timestampMs))
            }
        }

        return ChannelPolicy.orderedFeed(stubs, for: category).compactMap { map[$0.id] }
    }

    // MARK: - Search Results

    private var searchResultsList: some View {
        let showChats = selectedCategory == .all || selectedCategory == .direct
        let showChannels = selectedCategory == .all || selectedCategory == .channels
        let chats = showChats ? filteredConversations : []
        let subChannels = showChannels ? filteredSubscribedChannels : []
        let pubChannels = showChannels ? discoverableChannels : []
        let people = showChats ? newPeople : []

        return LazyVStack(spacing: 0) {
            if isSearching {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Поиск…").font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(16)
            }

            if !chats.isEmpty {
                sectionTitle("Чаты")
                ForEach(chats) { chat in
                    directChatRowButton(chat)
                    PeakDivider().padding(.leading, 86)
                }
            }

            if !subChannels.isEmpty || !pubChannels.isEmpty {
                sectionTitle("Каналы")
                ForEach(subChannels) { channel in
                    channelRowButton(channel, isSubscribed: true)
                    PeakDivider().padding(.leading, 86)
                }
                ForEach(pubChannels) { channel in
                    channelRowButton(channel, isSubscribed: false)
                    PeakDivider().padding(.leading, 86)
                }
            }

            if !people.isEmpty {
                sectionTitle("Пользователи")
                ForEach(people) { user in
                    Button { route = .chat(user) } label: { MessengerUserRow(user: user) }
                        .buttonStyle(PeakPressButtonStyle())
                    PeakDivider().padding(.leading, 86)
                }
            }

            if !isSearching && chats.isEmpty && subChannels.isEmpty && pubChannels.isEmpty && people.isEmpty {
                AppEmptyStateView(
                    icon: "magnifyingglass",
                    title: "Ничего не найдено",
                    description: selectedCategory == .channels
                        ? "Попробуйте другое название или @тег канала."
                        : "Попробуйте другое имя, @тег или текст сообщения."
                )
                .frame(minHeight: 280)
            }
        }
    }

    // MARK: - Rows & Empty States

    private func directChatRowButton(_ chat: ChatConversation) -> some View {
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
                pendingConfirmAction = .deleteChat(chat.peerUser)
            } label: {
                Label("Удалить чат у обоих", systemImage: "trash")
            }
            .tint(.red)
        }
    }

    private func channelRowButton(_ channel: ChannelModel, isSubscribed: Bool) -> some View {
        let isOwner = channel.ownerId == authRepo.currentUser?.id
        let isMuted = repo.isChannelMuted(channelId: channel.id)
        let isUnread = isSubscribed && repo.hasUnreadPosts(channel: channel)
        let isBusy = subscribingChannelIds.contains(channel.id)

        return MessengerChannelRow(
            channel: channel,
            isSubscribed: isSubscribed,
            isUnread: isUnread,
            isMuted: isMuted,
            isSubscribing: isBusy,
            onOpen: { route = .channel(channel) },
            onSubscribe: { subscribeToChannel(channel) }
        )
        .contextMenu {
            if isOwner {
                Button(role: .destructive) {
                    pendingConfirmAction = .deleteChannel(channel)
                } label: {
                    Label("Удалить канал", systemImage: "trash")
                }
                .tint(.red)
            } else if isSubscribed {
                Button(isMuted ? "Включить звук" : "Без звука", systemImage: isMuted ? "bell" : "bell.slash") {
                    SlooshHaptics.selection()
                    Task {
                        _ = await repo.setChannelMuted(channelId: channel.id, isMuted: !isMuted)
                    }
                }
                Button(role: .destructive) {
                    pendingConfirmAction = .leaveChannel(channel)
                } label: {
                    Label("Покинуть канал", systemImage: "rectangle.portrait.and.arrow.right")
                }
                .tint(.red)
            } else {
                Button("Подписаться", systemImage: "plus.circle") {
                    subscribeToChannel(channel)
                }
            }
        }
    }

    private func subscribeToChannel(_ channel: ChannelModel) {
        guard subscribingChannelIds.insert(channel.id).inserted else { return }
        SlooshHaptics.action()
        Task {
            let ok = await repo.subscribeToChannel(channel: channel)
            subscribingChannelIds.remove(channel.id)
            if ok {
                SlooshHaptics.success()
            } else {
                SlooshHaptics.error()
                ToastManager.shared.show(title: "Не удалось подписаться", icon: "exclamationmark.circle")
            }
        }
    }

    @ViewBuilder
    private func emptyState(for category: MessengerCategory) -> some View {
        if connection.state == .offline {
            AppEmptyStateView(
                icon: "wifi.slash",
                title: "Нет сети",
                description: "Чаты и каналы появятся, когда соединение восстановится."
            )
        } else if category != .channels && repo.listState == .failed {
            AppEmptyStateView(
                icon: "exclamationmark.bubble",
                title: "Не удалось загрузить чаты",
                description: "Проверьте соединение и попробуйте ещё раз.",
                action: .init(label: "Повторить", handler: {
                    Task {
                        await repo.retryConversations()
                        _ = await repo.fetchSubscribedChannels()
                    }
                })
            )
        } else if category != .channels && (repo.listState == .loading || repo.listState == .idle) {
            ProgressView("Загрузка чатов…")
        } else {
            switch category {
            case .all:
                AppEmptyStateView(
                    icon: "bubble.left.and.bubble.right",
                    title: "Пока нет переписок",
                    description: "Напишите другу или создайте свой киноканал.",
                    action: .init(label: "Написать сообщение", handler: { activeSheet = .newChat })
                )
            case .direct:
                AppEmptyStateView(
                    icon: "person.2",
                    title: "Нет личных чатов",
                    description: "Найдите собеседника по имени или @тегу.",
                    action: .init(label: "Написать сообщение", handler: { activeSheet = .newChat })
                )
            case .channels:
                AppEmptyStateView(
                    icon: "megaphone",
                    title: "Пока нет каналов",
                    description: "Создайте свой канал или найдите публичный по @тегу.",
                    action: .init(label: "Создать канал", handler: { activeSheet = .createChannel })
                )
            }
        }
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
        if activeSheet != nil || deferredRoute != nil {
            deferredRoute = next
            activeSheet = nil
        } else { route = next }
    }

    @MainActor
    private func performSearch() async {
        let requestedQuery = query
        let activeCategory = selectedCategory
        let userId = authRepo.currentUser?.id
        foundUsers = []
        foundChannels = []
        isSearching = !requestedQuery.isEmpty && authRepo.isAuthenticated
        guard isSearching else { return }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }

        let searchPeopleNow = (activeCategory == .all || activeCategory == .direct)
        let searchChannelsNow = (activeCategory == .all || activeCategory == .channels)

        async let usersTask: [SlooshUser] = searchPeopleNow
            ? repo.searchUsers(query: requestedQuery.text, publishResults: false)
            : []
        async let channelsTask: [ChannelModel] = searchChannelsNow
            ? repo.fetchPublicChannels(query: requestedQuery.text)
            : []

        let (usersResult, channelsResult) = await (usersTask, channelsTask)
        guard !Task.isCancelled,
              query == requestedQuery,
              selectedCategory == activeCategory,
              authRepo.currentUser?.id == userId else { return }
        foundUsers = usersResult
        foundChannels = channelsResult
        isSearching = false
    }
}

// MARK: - Horizontal Category Stage (Reuses Home/Profile CADisplayLink Swipe Engine)

private struct MessengerCategoryStageView<PageContent: View>: View {
    @Binding var selectedCategory: MessengerCategory
    @Binding var requestedCategory: MessengerCategory?
    @Binding var headerCategory: MessengerCategory?
    let metrics: HorizontalGalleryMetricsBox<MessengerCategory>
    @ObservedObject var swipe: HorizontalGallerySwipeController<MessengerCategory>
    let scrollProxy: ScrollViewProxy
    let pageWidth: CGFloat
    let emptyStateHeight: CGFloat
    @ViewBuilder let pageContent: (MessengerCategory) -> PageContent

    var body: some View {
        let all = MessengerCategory.allCases
        let activeCategory = selectedCategory
        let width = max(1, pageWidth)
        let fullPageHeight = max(HorizontalGalleryScrollMetrics.portraitScreenHeight, metrics.fullHeight)
        let stepStride = width + HorizontalGallerySwipeController<MessengerCategory>.pageGap
        let offset = swipe.effectiveOffset(current: activeCategory, in: all, pageWidth: width)

        ZStack(alignment: .topLeading) {
            ForEach(swipe.visibleCategories(current: activeCategory, in: all), id: \.self) { cat in
                let isActive = cat == activeCategory
                let rawSavedY = isActive ? 0 : (metrics.savedScrollOffsets[cat] ?? 0)
                let topBleed = metrics.topBleed(isActive: isActive, savedY: rawSavedY, extraTopMargin: 10)
                let xPos = isActive ? offset : (offset + (swipe.slideDirection > 0 ? stepStride : -stepStride))
                let yPos = isActive ? 0 : (metrics.topOffset - topBleed)
                let clipHeight: CGFloat? = isActive ? nil : (fullPageHeight + topBleed)

                pageContent(cat)
                    .offset(y: isActive ? 0 : -(rawSavedY - topBleed))
                    .frame(width: width, height: clipHeight, alignment: .top)
                    .clipped()
                    .allowsHitTesting(isActive)
                    .offset(x: xPos, y: yPos)
            }
        }
        .background(
            HorizontalGallerySwipeAttachment(
                onBegan: { translationX in
                    swipe.handlePanBegan(
                        translationX,
                        metrics: metrics,
                        current: selectedCategory,
                        in: all,
                        pageWidth: width,
                        onPreviewCandidate: { candidate, _ in
                            if let candidate {
                                if headerCategory != candidate {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                        headerCategory = candidate
                                    }
                                }
                            } else if headerCategory != nil {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    headerCategory = nil
                                }
                            }
                        },
                        isStillCurrent: { target in selectedCategory == target },
                        onCommitState: { target in
                            headerCategory = nil
                            selectedCategory = target
                        }
                    )
                },
                onChanged: { translationX in
                    swipe.handlePanChanged(
                        translationX,
                        metrics: metrics,
                        current: selectedCategory,
                        in: all,
                        pageWidth: width,
                        onPreviewCandidate: { candidate, _ in
                            if let candidate {
                                if headerCategory != candidate {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                        headerCategory = candidate
                                    }
                                }
                            } else if headerCategory != nil {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    headerCategory = nil
                                }
                            }
                        },
                        isStillCurrent: { target in selectedCategory == target },
                        onCommitState: { target in
                            headerCategory = nil
                            selectedCategory = target
                        }
                    )
                },
                onEnded: { translationX, velocityX, didFinish in
                    swipe.handlePanEnded(
                        translationX,
                        velocityX: velocityX,
                        didFinish: didFinish,
                        metrics: metrics,
                        current: selectedCategory,
                        in: all,
                        pageWidth: width,
                        onPrepareCommitHeader: { target in
                            if headerCategory != target {
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                                    headerCategory = target
                                }
                            }
                        },
                        onPrepareCancelHeader: {
                            if headerCategory != nil {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    headerCategory = nil
                                }
                            }
                        },
                        isStillCurrent: { target in selectedCategory == target },
                        onCommitState: { target in
                            headerCategory = nil
                            selectedCategory = target
                        }
                    )
                },
                onScrollViewFound: { sv in
                    if swipe.attachedScrollView !== sv {
                        swipe.attachedScrollView = sv
                    }
                },
                onWindowDismiss: {
                    if swipe.dragOffset != 0 || swipe.slideDirection != 0 {
                        swipe.resetImmediately {
                            headerCategory = nil
                        }
                    }
                }
            )
        )
        .onChange(of: requestedCategory) { _, target in
            guard let target else { return }
            requestedCategory = nil
            swipe.handleRequestedCategoryChange(
                to: target,
                metrics: metrics,
                current: selectedCategory,
                in: all,
                scrollToTop: {
                    withAnimation(.easeOut(duration: 0.24)) {
                        scrollProxy.scrollTo("messenger-scroll-top", anchor: .top)
                    }
                },
                onPrepareCommitHeader: { next in
                    if headerCategory != next {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                            headerCategory = next
                        }
                    }
                },
                isStillCurrent: { next in selectedCategory == next },
                onCommitState: { next in
                    headerCategory = nil
                    selectedCategory = next
                }
            )
        }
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

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(chat.peerUser.displayTitle)
                        .font(.body.bold())
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer()

                    Text(MessengerRowTimeFormatter.format(ms: chat.updatedAtMs))
                        .font(.system(size: 13))
                        .foregroundStyle(chat.unreadCount > 0 ? Color.primary : Color.secondary)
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
                            .foregroundStyle(Color(UIColor.systemBackground))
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
}

// MARK: - Channel Row

private struct MessengerChannelRow: View {
    let channel: ChannelModel
    let isSubscribed: Bool
    let isUnread: Bool
    let isMuted: Bool
    let isSubscribing: Bool
    let onOpen: () -> Void
    let onSubscribe: () -> Void

    private var subtitleText: String {
        if let last = channel.lastPostText?.trimmingCharacters(in: .whitespacesAndNewlines), !last.isEmpty {
            return last
        }
        if !channel.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return channel.description
        }
        return "\(channel.displayTag) · \(channel.formattedSubscriberCount)"
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onOpen) {
                HStack(spacing: 14) {
                    SlooshAvatarView(
                        avatarSource: channel.avatarUrl,
                        fallbackText: channel.name,
                        size: 56,
                        accentColor: channel.displayAccentColor,
                        isChannel: true,
                        showOnline: false
                    )

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .center, spacing: 5) {
                            Image(systemName: "megaphone.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)

                            Text(channel.name)
                                .font(.body.bold())
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if isSubscribed && isMuted {
                                Image(systemName: "bell.slash.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }

                            Spacer(minLength: 4)

                            if isSubscribed {
                                Text(MessengerRowTimeFormatter.format(ms: channel.lastPostTimestampMs ?? channel.updatedAtMs))
                                    .font(.system(size: 13))
                                    .foregroundStyle(isUnread && !isMuted ? Color.primary : Color.secondary)
                            }
                        }

                        HStack(alignment: .center, spacing: 8) {
                            Text(subtitleText)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            if isSubscribed && isUnread {
                                Circle()
                                    .fill(isMuted ? Color.secondary.opacity(0.6) : Color.primary)
                                    .frame(width: 9, height: 9)
                                    .accessibilityLabel(isMuted ? "Есть новые посты (без звука)" : "Есть новые посты")
                            }
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PeakPressButtonStyle())

            if !isSubscribed {
                Button(action: onSubscribe) {
                    Group {
                        if isSubscribing {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Text("Подписаться")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(.primary)
                    .glassForeground()
                    .padding(.horizontal, 12)
                    .frame(minHeight: 32)
                    .contentShape(Capsule())
                }
                .buttonStyle(.glassPress)
                .glassEffect(.regular.interactive(), in: Capsule())
                .disabled(isSubscribing)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

private enum MessengerRowTimeFormatter {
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

    static func format(ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        if Calendar.current.isDateInToday(date) {
            return timeFormatter.string(from: date)
        }
        return dateFormatter.string(from: date)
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
                    .foregroundStyle(.primary)

                if !user.displayTag.isEmpty {
                    Text(user.displayTag)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                } else {
                    Text("Пользователь sloosh")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.secondary.opacity(0.5))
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

    private var query: MessengerSearchQuery { MessengerSearchQuery(searchText) }

    private var displayedUsers: [SlooshUser] {
        if !query.isEmpty { return results }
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

extension View {
    func historyPaging(scrolling: Bool, overflows: Binding<Bool>, load: @escaping (Bool) -> Void) -> some View {
        onScrollGeometryChange(for: HistoryProximity.self) { geometry in
            HistoryProximity(
                contentHeight: geometry.contentSize.height, viewportHeight: geometry.containerSize.height,
                offsetY: geometry.contentOffset.y, topInset: geometry.contentInsets.top,
                bottomInset: geometry.contentInsets.bottom
            )
        } action: { previous, current in
            if overflows.wrappedValue != current.overflows { overflows.wrappedValue = current.overflows }
            if let earlier = current.direction(from: previous, scrolling: scrolling) {
                load(earlier)
            }
        }
    }
}

// Resolve the nearest scroll view at press time so reparenting cannot
// leave a stale reference to a different timeline or the navigation stack.
@MainActor
final class MessengerTimelineMotion {
    weak var marker: UIView?

    func stopMomentum() {
        var ancestor = marker?.superview
        while let view = ancestor {
            if let scroll = view as? UIScrollView {
                if scroll.isDecelerating { scroll.stopScrollingAndZooming() }
                return
            }
            ancestor = view.superview
        }
    }
}

struct MessengerTimelineMarker: UIViewRepresentable {
    let motion: MessengerTimelineMotion

    func makeUIView(context: Context) -> UIView {
        let marker = UIView()
        marker.isUserInteractionEnabled = false
        motion.marker = marker
        return marker
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        motion.marker = uiView
    }
}

private struct MessengerLatestPress: ButtonStyle {
    let motion: MessengerTimelineMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, pressed in
                if pressed { motion.stopMomentum() }
            }
    }
}

struct MessengerLatestButton: View {
    let motion: MessengerTimelineMotion
    let show: Bool
    let count: Int
    let isInputFocused: Bool
    let accessibilityTitle: String
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let badgeText = MessengerTimelineViewport.badgeText(for: count)
        let hudAnimation: Animation = show
            ? .spring(duration: 0.38, bounce: 0.08)
            : .easeOut(duration: 0.26)
        Button {
            // Accessibility activation can skip the pressed state.
            motion.stopMomentum()
            action()
        } label: {
            Image(systemName: "arrow.down").font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .glassForeground()
                .frame(width: ChatComposerLayout.controlSize, height: ChatComposerLayout.controlSize)
                .glassEffect(.regular.interactive(), in: Circle())
                .padding(ChatComposerLayout.arrowHitSlop)
                .contentShape(Rectangle())
        }
        .buttonStyle(MessengerLatestPress(motion: motion))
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
        .accessibilityLabel(accessibilityTitle)
        .padding(.top, 10 - ChatComposerLayout.arrowHitSlop)
        .padding(.horizontal, ChatComposerLayout.horizontalMargin(focused: isInputFocused) - ChatComposerLayout.arrowHitSlop)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: isInputFocused)
        .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.2), value: count)
        .opacity(show ? 1 : 0)
        .blur(radius: show || reduceMotion ? 0 : 14)
        .animation(reduceMotion ? .easeOut(duration: 0.14) : hudAnimation, value: show)
        .allowsHitTesting(show)
        .accessibilityHidden(!show)
    }
}
