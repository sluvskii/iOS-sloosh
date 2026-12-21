import SwiftUI

public struct ChannelInfoView: View {
    public let channel: ChannelModel
    public var onChannelUpdated: ((ChannelModel) -> Void)? = nil
    public var onChannelDeleted: (() -> Void)? = nil

    @ObservedObject private var authRepo = AuthRepository.shared
    @ObservedObject private var repo = MessengerRepository.shared
    @Environment(\.dismiss) private var dismiss

    private enum ChannelConfirmAction: Identifiable {
        case deleteChannel
        case leaveChannel

        var id: String {
            switch self {
            case .deleteChannel: return "deleteChannel"
            case .leaveChannel: return "leaveChannel"
            }
        }
    }

    @State private var currentChannel: ChannelModel
    @State private var showEditSheet: Bool = false
    @State private var pendingConfirmAction: ChannelConfirmAction? = nil
    @State private var isActionLoading: Bool = false

    public init(
        channel: ChannelModel,
        onChannelUpdated: ((ChannelModel) -> Void)? = nil,
        onChannelDeleted: (() -> Void)? = nil
    ) {
        self.channel = channel
        self.onChannelUpdated = onChannelUpdated
        self.onChannelDeleted = onChannelDeleted
        _currentChannel = State(initialValue: channel)
    }

    private var liveChannel: ChannelModel {
        repo.subscribedChannels.first(where: { $0.id == currentChannel.id })
            ?? repo.publicChannels.first(where: { $0.id == currentChannel.id })
            ?? currentChannel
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

    public var body: some View {
        let info = liveChannel
        List {
            // Header Section: Avatar + Title + Subscribers
            Section {
                VStack(spacing: 12) {
                    SlooshAvatarView(
                        avatarSource: info.avatarUrl,
                        fallbackText: info.name,
                        size: 104,
                        accentColor: info.displayAccentColor,
                        isChannel: true
                    )

                    VStack(spacing: 4) {
                        Text(info.name)
                            .font(.system(size: 25, weight: .bold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.center)

                        Text(info.formattedSubscriberCount)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
                .padding(.bottom, 6)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }

            // Info Section: Tag & Description
            Section {
                Button {
                    UIPasteboard.general.string = info.displayTag
                    SlooshHaptics.copy()
                    ToastManager.shared.show(title: "Тег скопирован", icon: "doc.on.doc")
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "at")
                            .foregroundStyle(.primary)
                            .font(.system(size: 18))
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Тег канала")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(info.displayTag)
                                .font(.body)
                                .foregroundStyle(.primary)
                        }
                        Spacer()
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)

                if !info.description.isEmpty {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "text.alignleft")
                            .foregroundStyle(.primary)
                            .font(.system(size: 18))
                            .frame(width: 24)
                            .padding(.top, 2)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Описание")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(info.description)
                                .font(.body)
                                .foregroundStyle(.primary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)
                }
            }

            // Actions Section
            Section {
                if isOwner {
                    Button(role: .destructive) {
                        pendingConfirmAction = .deleteChannel
                    } label: {
                        HStack(spacing: 12) {
                            if isActionLoading {
                                ProgressView()
                                    .frame(width: 24)
                            } else {
                                Image(systemName: "trash.fill")
                                    .foregroundStyle(.red)
                                    .font(.system(size: 18))
                                    .frame(width: 24)
                            }

                            Text("Удалить канал")
                                .font(.body)
                                .foregroundStyle(.red)
                        }
                        .padding(.vertical, 4)
                    }
                    .disabled(isActionLoading)
                } else if isSubscribed {
                    Button {
                        toggleMuteAction()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: isMuted ? "bell.fill" : "bell.slash.fill")
                                .foregroundStyle(.primary)
                                .font(.system(size: 18))
                                .frame(width: 24)

                            Text(isMuted ? "Включить звук" : "Без звука")
                                .font(.body)
                                .foregroundStyle(.primary)
                        }
                        .padding(.vertical, 4)
                    }

                    Button(role: .destructive) {
                        pendingConfirmAction = .leaveChannel
                    } label: {
                        HStack(spacing: 12) {
                            if isActionLoading {
                                ProgressView()
                                    .frame(width: 24)
                            } else {
                                Image(systemName: "rectangle.portrait.and.arrow.right")
                                    .foregroundStyle(.red)
                                    .font(.system(size: 18))
                                    .frame(width: 24)
                            }

                            Text("Покинуть канал")
                                .font(.body)
                                .foregroundStyle(.red)
                        }
                        .padding(.vertical, 4)
                    }
                    .disabled(isActionLoading)
                } else {
                    Button {
                        subscribeAction()
                    } label: {
                        HStack(spacing: 12) {
                            if isActionLoading {
                                ProgressView()
                                    .frame(width: 24)
                            } else {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(.primary)
                                    .font(.system(size: 18))
                                    .frame(width: 24)
                            }

                            Text("Подписаться на канал")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                        .padding(.vertical, 4)
                    }
                    .disabled(isActionLoading)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                ToolbarScreenTitle("Информация")
            }

            if isOwner {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Изм.") {
                        showEditSheet = true
                    }
                    .foregroundStyle(.primary)
                    .glassForeground()
                    .tint(.primary)
                }
            }
        }
        .sheet(isPresented: $showEditSheet) {
            ChannelEditorSheet(mode: .edit(channel: info) { updated in
                self.currentChannel = updated
                onChannelUpdated?(updated)
            })
        }
        .confirmationDialog(
            pendingConfirmAction == .deleteChannel
                ? "Удалить канал «\(info.name)»?"
                : "Покинуть канал «\(info.name)»?",
            isPresented: Binding(
                get: { pendingConfirmAction != nil },
                set: { if !$0 { pendingConfirmAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            if pendingConfirmAction == .deleteChannel {
                Button("Удалить канал", role: .destructive) {
                    deleteChannelAction()
                }
            } else if pendingConfirmAction == .leaveChannel {
                Button("Покинуть канал", role: .destructive) {
                    leaveChannelAction()
                }
            }
            Button("Отмена", role: .cancel) {
                pendingConfirmAction = nil
            }
        } message: {
            if pendingConfirmAction == .deleteChannel {
                Text("Все посты и подписчики канала будут удалены без возможности восстановления.")
            }
        }
        .tint(Color.primary)
    }

    // MARK: - Actions

    private func deleteChannelAction() {
        let targetId = liveChannel.id
        isActionLoading = true
        Task {
            let deleted = await repo.deleteChannel(channelId: targetId)
            isActionLoading = false
            if deleted {
                SlooshHaptics.destructive()
                dismiss()
                onChannelDeleted?()
            } else {
                SlooshHaptics.error()
                ToastManager.shared.show(title: "Не удалось удалить канал", icon: "exclamationmark.circle")
            }
        }
    }

    private func leaveChannelAction() {
        let targetId = liveChannel.id
        isActionLoading = true
        Task {
            let left = await repo.unsubscribeFromChannel(channelId: targetId)
            isActionLoading = false
            if left {
                SlooshHaptics.selection()
                dismiss()
            } else {
                SlooshHaptics.error()
                ToastManager.shared.show(title: "Не удалось покинуть канал", icon: "exclamationmark.circle")
            }
        }
    }

    private func subscribeAction() {
        let info = liveChannel
        isActionLoading = true
        Task {
            let ok = await repo.subscribeToChannel(channel: info)
            isActionLoading = false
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
