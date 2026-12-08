import SwiftUI
import PhotosUI

public struct ChannelInfoView: View {
    public let channel: ChannelModel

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
    @State private var isMuted: Bool = false
    @State private var showEditSheet: Bool = false
    @State private var pendingConfirmAction: ChannelConfirmAction? = nil
    @State private var isActionLoading: Bool = false
    @State private var scrollOffset: CGFloat = 0

    public init(channel: ChannelModel) {
        self.channel = channel
        self._currentChannel = State(initialValue: channel)
    }

    private var isOwner: Bool {
        guard let currentUserId = authRepo.currentUser?.id else { return false }
        return currentChannel.ownerId == currentUserId
    }

    private var isSubscribed: Bool {
        repo.isSubscribed(channelId: currentChannel.id)
    }

    private var subscriberCountText: String {
        let count = currentChannel.subscriberCount
        return "\(count) \(declensionSubscribers(count))"
    }

    public var body: some View {
        List {
            // Header Section: Avatar + Title + Subscribers
            Section {
                VStack(spacing: 12) {
                    SlooshAvatarView(
                        avatarSource: currentChannel.avatarUrl,
                        fallbackText: currentChannel.name,
                        size: 104,
                        isChannel: false
                    )

                    VStack(spacing: 4) {
                        Text(currentChannel.name)
                            .font(.system(size: 25, weight: .bold))
                            .foregroundColor(.primary)
                            .multilineTextAlignment(.center)

                        Text(subscriberCountText)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.secondary)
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
                // Tag row
                HStack(spacing: 12) {
                    Image(systemName: "at")
                        .foregroundStyle(Color.primary)
                        .font(.system(size: 18))
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Тег канала")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(currentChannel.displayTag)
                            .font(.body)
                            .foregroundColor(.primary)
                    }
                    Spacer()
                }
                .padding(.vertical, 4)

                // Description row (if present)
                if !currentChannel.description.isEmpty {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "text.alignleft")
                            .foregroundStyle(Color.primary)
                            .font(.system(size: 18))
                            .frame(width: 24)
                            .padding(.top, 2)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Описание")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text(currentChannel.description)
                                .font(.body)
                                .foregroundColor(.primary)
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
                            Image(systemName: "trash.fill")
                                .foregroundStyle(Color.red)
                                .font(.system(size: 18))
                                .frame(width: 24)

                            Text("Удалить канал")
                                .font(.body)
                                .foregroundColor(.red)
                        }
                        .padding(.vertical, 4)
                    }
                } else if isSubscribed {
                    Button {
                        toggleMuteAction()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: isMuted ? "bell.slash.fill" : "bell.fill")
                                .foregroundStyle(Color.primary)
                                .font(.system(size: 18))
                                .frame(width: 24)

                            Text(isMuted ? "Включить звук" : "Без звука")
                                .font(.body)
                                .foregroundColor(.primary)
                        }
                        .padding(.vertical, 4)
                    }

                    Button(role: .destructive) {
                        pendingConfirmAction = .leaveChannel
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                                .foregroundStyle(Color.red)
                                .font(.system(size: 18))
                                .frame(width: 24)

                            Text("Покинуть канал")
                                .font(.body)
                                .foregroundColor(.red)
                        }
                        .padding(.vertical, 4)
                    }
                } else {
                    Button {
                        subscribeAction()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "plus.circle.fill")
                                .foregroundStyle(Color.primary)
                                .font(.system(size: 18))
                                .frame(width: 24)

                            Text("Подписаться на канал")
                                .font(.body.weight(.semibold))
                                .foregroundColor(.primary)
                        }
                        .padding(.vertical, 4)
                    }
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
            EditChannelSheet(channel: currentChannel) { updated in
                self.currentChannel = updated
            }
        }
        .confirmationDialog(
            pendingConfirmAction == .deleteChannel
                ? "Удалить канал «\(currentChannel.name)»?"
                : "Покинуть канал «\(currentChannel.name)»?",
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
        isActionLoading = true
        Task {
            _ = await repo.deleteChannel(channelId: currentChannel.id)
            await MainActor.run {
                isActionLoading = false
                dismiss()
            }
        }
    }

    private func leaveChannelAction() {
        Task {
            _ = await repo.unsubscribeFromChannel(channelId: currentChannel.id)
            await MainActor.run {
                dismiss()
            }
        }
    }

    private func subscribeAction() {
        Task {
            _ = await repo.subscribeToChannel(channel: currentChannel)
        }
    }

    private func toggleMuteAction() {
        isMuted.toggle()
    }

    private func declensionSubscribers(_ count: Int) -> String {
        let remainder10 = count % 10
        let remainder100 = count % 100
        if remainder100 >= 11 && remainder100 <= 19 {
            return "подписчиков"
        }
        if remainder10 == 1 {
            return "подписчик"
        }
        if remainder10 >= 2 && remainder10 <= 4 {
            return "подписчика"
        }
        return "подписчиков"
    }
}

// MARK: - Edit Channel Sheet

public struct EditChannelSheet: View {
    public let channel: ChannelModel
    public let onSaved: (ChannelModel) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var repo = MessengerRepository.shared

    @State private var channelName: String
    @State private var channelTag: String
    @State private var channelDescription: String
    @State private var avatarDataString: String?
    @State private var selectedPhotoItem: PhotosPickerItem? = nil

    @State private var isCheckingTag: Bool = false
    @State private var tagStatusMessage: String? = nil
    @State private var isTagAvailable: Bool = true
    @State private var tagCheckTask: Task<Void, Never>? = nil
    @State private var isSaving: Bool = false
    @State private var errorMessage: String? = nil
    @State private var scrollOffset: CGFloat = 0

    public init(channel: ChannelModel, onSaved: @escaping (ChannelModel) -> Void) {
        self.channel = channel
        self.onSaved = onSaved
        self._channelName = State(initialValue: channel.name)
        self._channelTag = State(initialValue: channel.tag)
        self._channelDescription = State(initialValue: channel.description)
        self._avatarDataString = State(initialValue: channel.avatarUrl)
    }

    private var cleanTag: String {
        TagValidator.sanitize(channelTag)
    }

    private var isFormValid: Bool {
        guard !channelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isSaving else { return false }
        if cleanTag != channel.tag {
            return isTagAvailable && !cleanTag.isEmpty
        }
        return true
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    // Avatar & Photo Picker
                    avatarSection
                        .padding(.top, 8)

                    // Form Fields
                    formFields

                    if let error = errorMessage {
                        Text(error)
                            .font(.system(size: 14))
                            .foregroundColor(.red)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                    }

                    // Save Button
                    saveButton
                        .padding(.top, 8)
                        .padding(.bottom, 24)
                }
                .padding(.horizontal, 20)
            }
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .navigationTitle("Настройки канала")
            .navigationBarTitleDisplayMode(.inline)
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
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground {
            Color.clear.glassEffect(in: .rect)
        }
        .onDisappear {
            tagCheckTask?.cancel()
            tagCheckTask = nil
        }
    }

    private var avatarSection: some View {
        VStack(spacing: 12) {
            PhotosPicker(selection: $selectedPhotoItem, matching: .images, photoLibrary: .shared()) {
                ZStack(alignment: .bottomTrailing) {
                    SlooshAvatarView(
                        avatarSource: avatarDataString,
                        fallbackText: channelName.isEmpty ? "S" : channelName,
                        size: 96,
                        isChannel: false
                    )

                    Circle()
                        .fill(Color(UIColor.systemBackground))
                        .frame(width: 32, height: 32)
                        .overlay(
                            Circle()
                                .fill(Color.primary)
                                .frame(width: 28, height: 28)
                                .overlay(
                                    Image(systemName: "camera.fill")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundColor(Color(UIColor.systemBackground))
                                )
                        )
                        .offset(x: 2, y: 2)
                }
            }
            .buttonStyle(.plain)
            .onChange(of: selectedPhotoItem) { _, newItem in
                guard let newItem else { return }
                Task {
                    if let data = try? await newItem.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        if let compressedBase64 = AvatarImageProcessor.processAvatar(image: image) {
                            await MainActor.run {
                                self.avatarDataString = compressedBase64
                            }
                        }
                    }
                }
            }

            if avatarDataString != nil {
                Button {
                    self.avatarDataString = nil
                    self.selectedPhotoItem = nil
                } label: {
                    Text("Удалить фото")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.red)
                }
            }
        }
    }

    private var formFields: some View {
        VStack(spacing: 16) {
            // Name Field
            VStack(alignment: .leading, spacing: 6) {
                Text("НАЗВАНИЕ")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.secondary)
                    .padding(.leading, 4)

                TextField("Название канала", text: $channelName)
                    .font(.system(size: 16))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                    )
            }

            // Tag Field
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("ТЕГ КАНАЛА")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.secondary)
                    Spacer()
                    if isCheckingTag {
                        ProgressView()
                            .scaleEffect(0.7)
                    }
                }
                .padding(.leading, 4)

                HStack(spacing: 4) {
                    Text("@")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.secondary)

                    TextField("cinema_club", text: $channelTag)
                        .font(.system(size: 16))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onChange(of: channelTag) { _, newValue in
                            checkTagRealtime(newValue)
                        }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(
                            !cleanTag.isEmpty && !isTagAvailable
                                ? Color.red.opacity(0.5)
                                : Color.primary.opacity(0.1),
                            lineWidth: 1
                        )
                )

                if let msg = tagStatusMessage, !cleanTag.isEmpty {
                    Text(msg)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(isTagAvailable ? .secondary : .red)
                        .padding(.leading, 4)
                }
            }

            // Description Field
            VStack(alignment: .leading, spacing: 6) {
                Text("ОПИСАНИЕ")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.secondary)
                    .padding(.leading, 4)

                TextField("Описание", text: $channelDescription, axis: .vertical)
                    .lineLimit(2...4)
                    .font(.system(size: 15))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.primary.opacity(0.1), lineWidth: 1)
                    )
            }
        }
    }

    private var saveButton: some View {
        Button {
            saveChannelAction()
        } label: {
            HStack(spacing: 8) {
                if isSaving {
                    ProgressView()
                } else {
                    Image(systemName: "checkmark")
                        .font(.system(size: 16, weight: .bold))
                    Text("Сохранить")
                        .font(.system(size: 17, weight: .bold))
                }
            }
            .foregroundColor(.primary)
            .glassForeground(isEnabled: isFormValid)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .glassEffect(in: Capsule())
        }
        .disabled(!isFormValid)
        .buttonStyle(PeakPressButtonStyle())
    }

    private func checkTagRealtime(_ rawTag: String) {
        tagCheckTask?.cancel()
        let clean = TagValidator.sanitize(rawTag)
        guard !clean.isEmpty else {
            isCheckingTag = false
            tagStatusMessage = nil
            isTagAvailable = false
            return
        }

        if clean == channel.tag {
            isCheckingTag = false
            tagStatusMessage = "Текущий тег канала"
            isTagAvailable = true
            return
        }

        let validation = TagValidator.validate(clean)
        guard validation.isValid else {
            isCheckingTag = false
            tagStatusMessage = validation.message
            isTagAvailable = false
            return
        }

        isCheckingTag = true
        tagCheckTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let result = await repo.checkChannelTagAvailability(tag: clean, excludingChannelId: channel.id)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.cleanTag == clean else { return }
                self.isCheckingTag = false
                self.isTagAvailable = result.isAvailable
                self.tagStatusMessage = result.message
            }
        }
    }

    private func saveChannelAction() {
        guard isFormValid else { return }
        isSaving = true
        errorMessage = nil

        var updated = channel
        let oldTag = channel.tag
        updated.name = channelName.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.tag = cleanTag
        updated.description = channelDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.avatarUrl = avatarDataString

        Task {
            let success = await repo.updateChannelMetadata(channel: updated, oldTag: oldTag != updated.tag ? oldTag : nil)
            await MainActor.run {
                self.isSaving = false
                if success {
                    SlooshHaptics.success()
                    dismiss()
                    onSaved(updated)
                } else {
                    SlooshHaptics.error()
                    self.errorMessage = "Не удалось сохранить изменения."
                }
            }
        }
    }
}
