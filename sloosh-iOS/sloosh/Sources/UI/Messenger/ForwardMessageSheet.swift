import SwiftUI

// MARK: - Forwardable Messenger Payload

public enum ForwardPayload: Identifiable, Sendable {
    case chatMessage(message: ChatMessage, authorName: String?)
    case channelPost(post: ChannelPost, channelName: String)

    public var id: String {
        switch self {
        case .chatMessage(let msg, _):
            return "msg_\(msg.id)"
        case .channelPost(let post, _):
            return "post_\(post.id)"
        }
    }

    public var previewTitle: String {
        switch self {
        case .chatMessage(let msg, let authorName):
            if let fwd = msg.forwardedFromName, !fwd.isEmpty {
                return "От \(fwd)"
            }
            if let authorName, !authorName.isEmpty {
                return "От \(authorName)"
            }
            return "Переслать сообщение"
        case .channelPost(_, let channelName):
            return "Из канала «\(channelName)»"
        }
    }

    public var previewBody: String {
        switch self {
        case .chatMessage(let msg, _):
            if let media = msg.media {
                if media.isTierList { return "Тир-лист: \(media.title)" }
                if media.isClip { return "Момент: \(media.title)" }
                return "Фильм: \(media.title)"
            }
            if let party = msg.watchParty {
                return "Совместный просмотр: \(party.title)"
            }
            let text = msg.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? "Сообщение" : text
        case .channelPost(let post, _):
            if let media = post.media {
                return "Фильм: \(media.title)"
            }
            let text = post.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? "Пост из канала" : text
        }
    }

    public var previewIcon: String {
        switch self {
        case .chatMessage(let msg, _):
            if let media = msg.media {
                if media.isTierList { return "list.star" }
                if media.isClip { return "sparkles.tv" }
                return "film"
            }
            if msg.watchParty != nil { return "shareplay" }
            return "text.bubble"
        case .channelPost(let post, _):
            return post.media != nil ? "film" : "megaphone"
        }
    }
}

// MARK: - Multi-Select Forward Sheet (iOS 26 Liquid Glass)

public struct ForwardMessageSheet: View {
    public let payload: ForwardPayload
    public var onForwarded: ((Int) -> Void)? = nil

    @ObservedObject private var repo = MessengerRepository.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var searchText: String = ""
    @State private var foundUsers: [SlooshUser] = []
    @State private var isSearching: Bool = false
    @State private var selectedUsers: [SlooshUser] = []
    @State private var isSending: Bool = false
    @State private var sentIDs: [String: String] = [:]
    @State private var outcomes: [String: MessageDeliveryStatus] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(payload: ForwardPayload, onForwarded: ((Int) -> Void)? = nil) {
        self.payload = payload
        self.onForwarded = onForwarded
    }

    private var query: MessengerSearchQuery { MessengerSearchQuery(searchText) }

    private var recentPeers: [SlooshUser] {
        let sorted = repo.conversations.sorted { $0.updatedAtMs > $1.updatedAtMs }.map(\.peerUser)
        if query.isEmpty { return sorted }
        return sorted.filter {
            query.matches(name: $0.displayTitle, tag: $0.displayTag)
        }
    }

    private var extraSearchUsers: [SlooshUser] {
        guard !query.isEmpty else { return [] }
        let existingIds = Set(recentPeers.map(\.id))
        return foundUsers.filter { !existingIds.contains($0.id) }
    }

    private var selectedIds: Set<String> {
        Set(selectedUsers.map(\.id))
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                Color.clear.ignoresSafeArea()

                ScrollView {
                    LazyVStack(spacing: 0) {
                        // Compact preview of forwarded content
                        previewHeader
                            .padding(.horizontal, 16)
                            .padding(.top, 8)
                            .padding(.bottom, 12)

                        if !outcomes.isEmpty {
                            ForEach(selectedUsers) { user in
                                HStack {
                                    Text(user.displayTitle)
                                    Spacer()
                                    Text(outcomes[user.id] == .sent ? "Отправлено" :
                                         outcomes[user.id] == .sending ? "В очереди" : "Не удалось")
                                        .foregroundStyle(.secondary)
                                }.padding()
                            }
                        } else {
                            if isSearching {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Поиск пользователей…")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                            }

                            if !recentPeers.isEmpty {
                                sectionHeader(query.isEmpty ? "Недавние чаты" : "Чаты")
                                ForEach(recentPeers) { user in
                                    recipientRow(user: user)
                                    PeakDivider().padding(.leading, 82)
                                }
                            }

                            if !extraSearchUsers.isEmpty {
                                sectionHeader("Пользователи")
                                ForEach(extraSearchUsers) { user in
                                    recipientRow(user: user)
                                    PeakDivider().padding(.leading, 82)
                                }
                            }
                        }
                    }
                    .padding(.bottom, selectedUsers.isEmpty ? 20 : 88)
                }
                .overlay {
                    if outcomes.isEmpty && recentPeers.isEmpty && extraSearchUsers.isEmpty && !isSearching {
                        AppEmptyStateView(
                            icon: query.isEmpty ? "arrowshape.turn.up.right" : "magnifyingglass",
                            title: query.isEmpty ? "Кому переслать?" : "Ничего не найдено",
                            description: query.isEmpty
                                ? "Найдите получателя по имени или @тегу."
                                : "Проверьте имя или @тег и попробуйте ещё раз.",
                            style: .compact
                        )
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .scrollEdgeEffectStyle(.soft, for: .all)
            }
            .onReceive(repo.messageDeliveryPublisher) { event in
                if let peer = sentIDs.first(where: { $0.value == event.messageId })?.key {
                    outcomes[peer] = event.status
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !selectedUsers.isEmpty {
                    sendFooterButton
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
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
                    ToolbarScreenTitle("Переслать")
                }
            }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.2), value: selectedUsers.count)
        .task(id: query.text) {
            await performSearch()
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground { Color.clear.glassEffect(in: .rect) }
        .tint(.primary)
    }

    private var previewHeader: some View {
        HStack(spacing: 10) {
            Capsule()
                .fill(Color.primary.opacity(0.65))
                .frame(width: 3, height: 34)

            Image(systemName: payload.previewIcon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(payload.previewTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(payload.previewBody)
                    .font(.system(size: 13.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 6)
    }

    private func recipientRow(user: SlooshUser) -> some View {
        let isSelected = selectedIds.contains(user.id)
        return Button {
            SlooshHaptics.selection()
            toggleSelection(user)
        } label: {
            HStack(spacing: 14) {
                SlooshAvatarView(user: user, size: 50, showOnline: true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(user.displayTitle)
                        .font(.system(size: 16.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if !user.displayTag.isEmpty {
                        Text(user.displayTag)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                ZStack {
                    Circle()
                        .strokeBorder(
                            isSelected ? Color.clear : Color.primary.opacity(0.28),
                            lineWidth: 1.5
                        )
                        .background(
                            Circle()
                                .fill(isSelected ? (colorScheme == .dark ? Color.white : Color.black) : Color.clear)
                        )
                        .frame(width: 24, height: 24)

                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.4).combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.35), value: isSelected)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(PeakPressButtonStyle())
    }

    private var sendFooterButton: some View {
        Button {
            if outcomes.isEmpty { performForward() }
            else {
                onForwarded?(outcomes.values.filter { $0 == .sent }.count)
                dismiss()
            }
        } label: {
            HStack(spacing: 8) {
                if isSending {
                    ProgressView()
                        .tint(colorScheme == .dark ? Color.black : Color.white)
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrowshape.turn.up.right.fill")
                        .font(.system(size: 14, weight: .bold))
                }
                Text(!outcomes.isEmpty ? "Готово" : selectedUsers.count == 1 ? "Переслать" : "Переслать (\(selectedUsers.count))")
                    .font(.system(size: 16, weight: .bold))
            }
            .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
            .glassForeground(isInverted: true)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background(
                Capsule()
                    .fill(colorScheme == .dark ? Color.white : Color.black)
            )
            .glassEffect(.regular.interactive(), in: Capsule())
        }
        .buttonStyle(.glassPress)
        .disabled(isSending)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private func toggleSelection(_ user: SlooshUser) {
        if let idx = selectedUsers.firstIndex(where: { $0.id == user.id }) {
            selectedUsers.remove(at: idx)
        } else {
            selectedUsers.append(user)
        }
    }

    @MainActor
    private func performSearch() async {
        let requested = query
        foundUsers = []
        isSearching = !requested.isEmpty
        guard isSearching else { return }
        do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
        let results = await repo.searchUsers(query: requested.text, publishResults: false)
        guard !Task.isCancelled, query == requested else { return }
        foundUsers = results
        isSearching = false
    }

    private func performForward() {
        let recipients = selectedUsers
        guard !recipients.isEmpty, !isSending else { return }
        isSending = true
        SlooshHaptics.send()

        switch payload {
        case .chatMessage(let message, let name):
            sentIDs = repo.forwardMessage(message, fromAuthorName: name, toPeerUsers: recipients)
        case .channelPost(let post, let name):
            sentIDs = repo.forwardChannelPost(post, fromChannelName: name, toPeerUsers: recipients)
        }
        for peer in recipients {
            outcomes[peer.id] = sentIDs[peer.id] == nil ? .failed : .sending
        }
        isSending = false
    }
}
