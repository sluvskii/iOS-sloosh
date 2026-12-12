import SwiftUI

// MARK: - Watch Party Friend Picker (Liquid Glass Sheet)

struct WatchPartyFriendPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var messengerRepo = MessengerRepository.shared
    @ObservedObject private var presenceService = UserPresenceService.shared
    @State private var searchText = ""
    let onSelectFriend: (SlooshUser) -> Void

    private var filteredConversations: [ChatConversation] {
        let list = messengerRepo.conversations
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            return list
        }
        return list.filter {
            $0.peerUser.displayTitle.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.clear.ignoresSafeArea()

                if messengerRepo.conversations.isEmpty {
                    emptyStateView
                } else if filteredConversations.isEmpty {
                    searchEmptyStateView
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(filteredConversations) { conv in
                                conversationRow(conv)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .padding(.bottom, 32)
                    }
                    .scrollEdgeEffectStyle(.soft, for: .all)
                }
            }
            .navigationTitle("Смотреть вместе")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Поиск друга...")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") {
                        dismiss()
                    }
                    .foregroundColor(.secondary)
                    .tint(.primary)
                }
            }
        }
        .presentationDetents([.medium, .fraction(0.75)])
        .presentationDragIndicator(.visible)
        .presentationBackground { Color.clear.glassEffect(in: .rect) }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .task {
            await messengerRepo.fetchConversations()
        }
        .autoRetryOnReconnect(when: messengerRepo.conversations.isEmpty) {
            await messengerRepo.fetchConversations()
        }
    }

    // MARK: - Row

    private func conversationRow(_ conv: ChatConversation) -> some View {
        Button {
            SlooshHaptics.send()
            dismiss()
            onSelectFriend(conv.peerUser)
        } label: {
            HStack(spacing: 12) {
                // Unified avatar with live WebSocket online status badge
                let isLiveOnline = presenceService.getCachedPresence(userId: conv.peerUser.id)?.isOnline ?? conv.peerUser.isCurrentlyOnline
                SlooshAvatarView(
                    avatarSource: conv.peerUser.avatarUrl,
                    fallbackText: conv.peerUser.displayTitle,
                    size: 44,
                    isChannel: false,
                    showOnline: true,
                    isOnline: isLiveOnline
                )

                // Name & status
                VStack(alignment: .leading, spacing: 3) {
                    Text(conv.peerUser.displayTitle)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)

                    if !conv.lastMessageText.isEmpty {
                        Text(conv.lastMessageText)
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                }

                Spacer()

                // SharePlay action icon
                Image(systemName: "shareplay")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Color.green)
                    .frame(width: 36, height: 36)
                    .glassEffect(.regular.interactive(), in: Circle())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Empty States

    private var emptyStateView: some View {
        AppEmptyStateView(
            icon: "person.2.slash",
            title: "Нет недавних диалогов",
            description: "Начните переписку с другом в мессенджере, чтобы пригласить его к просмотру.",
            style: .compact
        )
        .padding(.vertical, 40)
    }

    private var searchEmptyStateView: some View {
        AppEmptyStateView(
            icon: "magnifyingglass",
            title: "Ничего не найдено",
            description: "По запросу «\(searchText)» нет диалогов.",
            style: .compact
        )
        .padding(.vertical, 40)
    }
}
