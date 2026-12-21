import SwiftUI
import PhotosUI

/// Единый экран создания и редактирования канала (iOS 26 Liquid Glass).
public struct ChannelEditorSheet: View {
    public enum Mode {
        case create(onCreated: (ChannelModel) -> Void)
        case edit(channel: ChannelModel, onSaved: (ChannelModel) -> Void)
    }

    public let mode: Mode

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var repo = MessengerRepository.shared

    @State private var channelName: String
    @State private var channelTag: String
    @State private var channelDescription: String
    @State private var avatarDataString: String?
    @State private var selectedPhotoItem: PhotosPickerItem? = nil

    @State private var isCheckingTag: Bool = false
    @State private var tagStatusMessage: String? = nil
    @State private var isTagAvailable: Bool
    @State private var tagCheckTask: Task<Void, Never>? = nil
    @State private var isSaving: Bool = false
    @State private var errorMessage: String? = nil

    public init(mode: Mode) {
        self.mode = mode
        switch mode {
        case .create:
            _channelName = State(initialValue: "")
            _channelTag = State(initialValue: "")
            _channelDescription = State(initialValue: "")
            _avatarDataString = State(initialValue: nil)
            _isTagAvailable = State(initialValue: false)
        case .edit(let channel, _):
            _channelName = State(initialValue: channel.name)
            _channelTag = State(initialValue: channel.tag)
            _channelDescription = State(initialValue: channel.description)
            _avatarDataString = State(initialValue: channel.avatarUrl)
            _isTagAvailable = State(initialValue: true)
        }
    }

    private var existingChannel: ChannelModel? {
        if case .edit(let channel, _) = mode { return channel }
        return nil
    }

    private var cleanTag: String {
        TagValidator.sanitize(channelTag)
    }

    private var nameValidation: (isValid: Bool, message: String?) {
        ChannelPolicy.validateName(channelName)
    }

    private var descriptionValidation: (isValid: Bool, message: String?) {
        ChannelPolicy.validateDescription(channelDescription)
    }

    private var isTagReady: Bool {
        if let existing = existingChannel, cleanTag == existing.tag {
            return !cleanTag.isEmpty
        }
        return isTagAvailable && !cleanTag.isEmpty && !isCheckingTag
    }

    private var isFormValid: Bool {
        nameValidation.isValid && descriptionValidation.isValid && isTagReady && !isSaving
    }

    private var navigationTitleText: String {
        existingChannel == nil ? "Новый канал" : "Настройки канала"
    }

    private var submitTitle: String {
        existingChannel == nil ? "Создать канал" : "Сохранить"
    }

    private var submitIcon: String {
        existingChannel == nil ? "megaphone.fill" : "checkmark"
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    avatarSection
                        .padding(.top, 12)

                    formFieldsSection

                    if let error = errorMessage {
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                    }

                    submitButton
                        .padding(.top, 4)
                        .padding(.bottom, 24)
                }
                .padding(.horizontal, 20)
            }
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .navigationTitle(navigationTitleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                        .foregroundStyle(.secondary)
                        .tint(.primary)
                }
            }
        }
        .tint(Color.primary)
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

    // MARK: - Subviews

    private var avatarSection: some View {
        VStack(spacing: 12) {
            PhotosPicker(selection: $selectedPhotoItem, matching: .images, photoLibrary: .shared()) {
                ZStack(alignment: .bottomTrailing) {
                    SlooshAvatarView(
                        avatarSource: avatarDataString,
                        fallbackText: channelName.isEmpty ? (cleanTag.isEmpty ? "S" : cleanTag) : channelName,
                        size: 96,
                        isChannel: true
                    )

                    Circle()
                        .fill(Color(UIColor.systemBackground))
                        .frame(width: 32, height: 32)
                        .overlay {
                            Circle()
                                .fill(Color.primary)
                                .frame(width: 28, height: 28)
                                .overlay {
                                    Image(systemName: "camera.fill")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(Color(UIColor.systemBackground))
                                }
                        }
                        .offset(x: 2, y: 2)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Выбрать фото канала")
            .onChange(of: selectedPhotoItem) { _, newItem in
                guard let newItem else { return }
                Task {
                    if let data = try? await newItem.loadTransferable(type: Data.self),
                       let image = UIImage(data: data),
                       let compressedBase64 = AvatarImageProcessor.processAvatar(image: image) {
                        await MainActor.run {
                            self.avatarDataString = compressedBase64
                        }
                    }
                }
            }

            if existingChannel == nil {
                VStack(spacing: 3) {
                    Text(channelName.isEmpty ? "Название канала" : channelName)
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(channelName.isEmpty ? .secondary : .primary)
                        .lineLimit(1)

                    if !cleanTag.isEmpty {
                        Text("@\(cleanTag)")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if avatarDataString != nil {
                Button("Удалить фото", role: .destructive) {
                    avatarDataString = nil
                    selectedPhotoItem = nil
                }
                .font(.footnote.weight(.medium))
            }
        }
    }

    private var formFieldsSection: some View {
        VStack(spacing: 16) {
            fieldBlock(title: "НАЗВАНИЕ", footer: nameErrorHint, footerIsError: nameErrorHint != nil) {
                TextField("Например: КиноКлуб sloosh", text: $channelName)
                    .font(.body)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }

            fieldBlock(
                title: "ТЕГ КАНАЛА",
                showSpinner: isCheckingTag,
                footer: (!cleanTag.isEmpty ? tagStatusMessage : nil),
                footerIsError: !cleanTag.isEmpty && !isTagAvailable
            ) {
                HStack(spacing: 4) {
                    Text("@")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)

                    TextField("cinema_club", text: $channelTag)
                        .font(.body)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onChange(of: channelTag) { _, newValue in
                            checkTagRealtime(newValue)
                        }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }

            fieldBlock(title: "ОПИСАНИЕ", footer: descriptionValidation.message, footerIsError: !descriptionValidation.isValid) {
                TextField("О чём этот канал? (необязательно)", text: $channelDescription, axis: .vertical)
                    .lineLimit(2...5)
                    .font(.subheadline)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private var nameErrorHint: String? {
        let trimmed = channelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !nameValidation.isValid else { return nil }
        return nameValidation.message
    }

    private func fieldBlock<Content: View>(
        title: String,
        showSpinner: Bool = false,
        footer: String? = nil,
        footerIsError: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if showSpinner {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            .padding(.leading, 6)

            content()

            if let footer, !footer.isEmpty {
                Text(footer)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(footerIsError ? Color.red : Color.secondary)
                    .padding(.leading, 6)
            }
        }
    }

    private var submitButton: some View {
        Button {
            submitAction()
        } label: {
            HStack(spacing: 8) {
                if isSaving {
                    ProgressView()
                } else {
                    Image(systemName: submitIcon)
                        .font(.system(size: 16, weight: .semibold))
                    Text(submitTitle)
                        .font(.body.weight(.semibold))
                }
            }
            .foregroundStyle(.primary)
            .glassForeground(isEnabled: isFormValid)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .contentShape(Capsule())
        }
        .buttonStyle(.glassPress)
        .glassEffect(.regular.interactive(), in: Capsule())
        .disabled(!isFormValid)
    }

    // MARK: - Actions

    private func checkTagRealtime(_ rawTag: String) {
        tagCheckTask?.cancel()
        let clean = TagValidator.sanitize(rawTag)
        guard !clean.isEmpty else {
            isCheckingTag = false
            tagStatusMessage = nil
            isTagAvailable = false
            return
        }

        if let existing = existingChannel, clean == existing.tag {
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
        let excludeId = existingChannel?.id
        tagCheckTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let result = await repo.checkChannelTagAvailability(tag: clean, excludingChannelId: excludeId)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.cleanTag == clean else { return }
                self.isCheckingTag = false
                self.isTagAvailable = result.isAvailable
                self.tagStatusMessage = result.message
            }
        }
    }

    private func submitAction() {
        guard isFormValid else { return }
        isSaving = true
        errorMessage = nil

        let trimmedName = channelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDesc = channelDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let tag = cleanTag
        let avatar = avatarDataString

        Task {
            switch mode {
            case .create(let onCreated):
                if let created = await repo.createChannel(
                    name: trimmedName,
                    description: trimmedDesc,
                    tag: tag,
                    avatarUrl: avatar
                ) {
                    isSaving = false
                    SlooshHaptics.success()
                    dismiss()
                    onCreated(created)
                } else {
                    isSaving = false
                    SlooshHaptics.error()
                    errorMessage = NetworkMonitor.shared.isConnected
                        ? "Не удалось создать канал. Возможно, тег уже занят."
                        : "Нет сети. Проверьте подключение и попробуйте снова."
                }

            case .edit(let channel, let onSaved):
                var updated = channel
                let oldTag = channel.tag
                updated.name = trimmedName
                updated.tag = tag
                updated.description = trimmedDesc
                updated.avatarUrl = avatar

                let saved = await repo.updateChannelMetadata(
                    channel: updated,
                    oldTag: oldTag != updated.tag ? oldTag : nil
                )
                isSaving = false
                if saved {
                    SlooshHaptics.success()
                    dismiss()
                    onSaved(updated)
                } else {
                    SlooshHaptics.error()
                    errorMessage = NetworkMonitor.shared.isConnected
                        ? "Не удалось сохранить изменения. Попробуйте снова."
                        : "Нет сети. Изменения не сохранены."
                }
            }
        }
    }
}
