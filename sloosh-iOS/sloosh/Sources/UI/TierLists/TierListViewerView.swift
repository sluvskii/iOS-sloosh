import SwiftUI

/// Публичный просмотрщик тир-листа: чистая системная навигация (Back слева не перекрыт),
/// лайк, экспорт картинки с предпросмотром и меню действий справа, единые 16pt отступы.
struct TierListViewerView: View {
    let listId: String
    var initialList: TierList?

    @Environment(\.dismiss) private var dismiss
    @StateObject private var repo = TierListsRepository.shared
    @State private var list: TierList?
    @State private var isLoading: Bool
    @State private var isLiked: Bool
    @State private var showAuthorProfile = false
    @State private var editorList: TierList?
    @State private var isLiking = false
    @State private var showDeleteConfirmation = false
    @State private var actionError: String?
    @State private var showFriendSheet = false
    @State private var showExportSheet = false
    @State private var detailsItem: TierListItem?

    private enum ViewerSheetDestination: Identifiable {
        case friend
        case export

        var id: String {
            switch self {
            case .friend: return "friend"
            case .export: return "export"
            }
        }
    }

    private var activeViewerSheet: Binding<ViewerSheetDestination?> {
        Binding(
            get: {
                if showExportSheet { return .export }
                if showFriendSheet { return .friend }
                return nil
            },
            set: { newValue in
                switch newValue {
                case .friend:
                    showExportSheet = false
                    showFriendSheet = true
                case .export:
                    showFriendSheet = false
                    showExportSheet = true
                case .none:
                    showFriendSheet = false
                    showExportSheet = false
                }
            }
        )
    }

    init(listId: String, initialList: TierList? = nil) {
        self.listId = listId
        self.initialList = initialList
        let primed = initialList ?? TierListsRepository.shared.cachedList(id: listId)
        _list = State(initialValue: primed)
        _isLoading = State(initialValue: primed == nil)
        _isLiked = State(initialValue: TierListsRepository.shared.isLiked(listId))
    }

    private var isAuthor: Bool {
        guard let current = list, let uid = AuthRepository.shared.currentUser?.id else { return false }
        return current.authorId == uid
    }

    var body: some View {
        scrollSection
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .tint(.primary)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    ToolbarScreenTitle("Тир-лист")
                }
                trailingToolbarItems
            }
            .task(id: listId) { await load(force: false) }
            .onChange(of: repo.publicLists) { _, updated in
                syncFromFeed(updated)
            }
            .onChange(of: repo.authorListsById) { _, map in
                if let authorId = list?.authorId, let authorLists = map[authorId] {
                    syncFromFeed(authorLists)
                }
            }
            .navigationDestination(item: $detailsItem) { item in
                detailsDestination(item)
            }
            .navigationDestination(isPresented: $showAuthorProfile) {
                authorDestination
            }
            .navigationDestination(item: $editorList) { draft in
                TierListEditorView(
                    draft: draft,
                    onPublished: { updated in
                        if updated.id == listId { list = updated }
                    },
                    onDismiss: {}
                )
            }
            .sheet(item: activeViewerSheet) { sheet in
                switch sheet {
                case .friend:
                    friendSheet
                case .export:
                    if let current = list {
                        TierListExportSheet(list: current, authorName: current.authorName)
                    }
                }
            }
            .confirmationDialog("Удалить тир-лист?", isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
                Button("Удалить", role: .destructive) {
                    Task {
                        do {
                            try await repo.deleteList(id: listId)
                            dismiss()
                        } catch {
                            actionError = "Не удалось удалить тир-лист. Повторите попытку."
                        }
                    }
                }
                Button("Отмена", role: .cancel) {}
            }
            .alert("Не удалось выполнить действие", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
                Button("Понятно", role: .cancel) {}
            } message: {
                Text(actionError ?? "")
            }
    }

    // MARK: - Скролл-контент

    @ViewBuilder
    private var scrollSection: some View {
        ScrollView {
            if isLoading && list == nil {
                ProgressView()
                    .controlSize(.large)
                    .tint(.primary)
                    .frame(maxWidth: .infinity, minHeight: 340)
            } else if let current = list {
                listContent(current)
            } else {
                AppEmptyStateView(
                    icon: "list.star",
                    title: "Тир-лист не найден",
                    description: "Возможно, автор удалил его или ссылка устарела."
                )
                .frame(minHeight: 360)
            }
        }
        .scrollIndicators(.hidden)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .refreshable {
            await load(force: true)
        }
        .autoRetryOnReconnect(when: list == nil && !isLoading) {
            await load(force: true)
        }
    }

    @ViewBuilder
    private func listContent(_ current: TierList) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            headerCard(current)
            boardSection(current)
        }
        .padding(.top, 8)
        .padding(.bottom, 32)
    }

    @ViewBuilder
    private func headerCard(_ current: TierList) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(current.title)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)

                if let subtitle = current.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()
                .opacity(0.35)

            Button {
                showAuthorProfile = true
            } label: {
                HStack(spacing: 10) {
                    SlooshAvatarView(avatarSource: current.authorAvatar, fallbackText: current.authorName, size: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(current.authorName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("\(current.dateText) · \(TierTextFormatter.titlesCount(current.itemsCount))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 10) {
                        statItem(icon: "heart.fill", value: current.likesCount ?? 0)
                        statItem(icon: "eye", value: current.viewsCount ?? 0)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )
        .padding(.horizontal, 16)
    }

    private func statItem(icon: String, value: Int) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
            Text("\(value)")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
        }
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func boardSection(_ current: TierList) -> some View {
        TierListBoardView(
            mode: .view,
            rows: .constant(current.rows),
            unranked: .constant(current.unranked),
            onTapItem: nil,
            onOpenDetails: { item in
                detailsItem = item
            }
        )
    }

    // MARK: - Тулбар (без перекрытия системной кнопки Back)

    @ToolbarContentBuilder
    private var trailingToolbarItems: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                Task { await toggleLike() }
            } label: {
                Image(systemName: isLiked ? "heart.fill" : "heart")
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isLiked ? Color.red : Color.primary)
                    .glassForeground(isEnabled: !isLiked)
                    .symbolEffect(.bounce, value: isLiked)
            }
            .tint(isLiked ? Color.red : Color.primary)
            .disabled(list == nil || isLiking)
            .accessibilityLabel(isLiked ? "Убрать лайк" : "Нравится")
        }

        ToolbarItem(placement: .topBarTrailing) {
            Button {
                showExportSheet = true
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .glassForeground()
            }
            .tint(.primary)
            .disabled(list == nil)
            .accessibilityLabel("Сохранить или поделиться картинкой")
        }

        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button {
                    showFriendSheet = true
                } label: {
                    Label("Отправить другу", systemImage: "paperplane")
                }

                Button {
                    forkToNewDraft()
                } label: {
                    Label("Сделать свой на основе", systemImage: "square.and.pencil")
                }

                if isAuthor, let current = list {
                    Divider()
                    Button {
                        editorList = current
                    } label: {
                        Label("Редактировать", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        showDeleteConfirmation = true
                    } label: {
                        Label("Удалить тир-лист", systemImage: "trash")
                            .foregroundStyle(Color.red)
                    }
                    .tint(.red)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .glassForeground()
            }
            .tint(.primary)
            .disabled(list == nil)
            .accessibilityLabel("Действия")
        }
    }

    // MARK: - Навигационные цели

    @ViewBuilder
    private func detailsDestination(_ item: TierListItem) -> some View {
        DetailsView(movieId: item.detailsId, mediaType: item.mediaType)
    }

    @ViewBuilder
    private var authorDestination: some View {
        if let author = list {
            UserProfileDetailView(
                user: SlooshUser(
                    id: author.authorId,
                    displayName: author.authorName,
                    tag: author.authorTag,
                    avatarUrl: author.authorAvatar
                ),
                chatContext: false
            )
        }
    }

    @ViewBuilder
    private var friendSheet: some View {
        if let current = list {
            ShareToFriendSheet(tierList: current)
        }
    }

    // MARK: - Логика

    private func load(force: Bool) async {
        if list == nil {
            list = initialList ?? repo.cachedList(id: listId)
        }
        if let current = list {
            isLoading = false
            isLiked = repo.isLiked(current.id)
            repo.recordView(current.id)
        }
        let loaded = await repo.fetchList(id: listId, force: force)
        guard !Task.isCancelled else { return }
        if let loaded {
            list = loaded
            isLiked = repo.isLiked(loaded.id)
            repo.recordView(loaded.id)
        } else if list == nil {
            list = initialList
        }
        isLoading = false
    }

    private func syncFromFeed(_ updated: [TierList]) {
        if let current = list, let fresh = updated.first(where: { $0.id == current.id }) {
            list = fresh
        }
    }

    private func toggleLike() async {
        guard !isLiking, let current = list else { return }
        isLiking = true
        defer { isLiking = false }

        let previousLiked = isLiked
        let previousCount = current.likesCount ?? 0
        let optimisticLiked = !previousLiked
        let optimisticCount = max(0, previousCount + (optimisticLiked ? 1 : -1))
        isLiked = optimisticLiked
        list?.likesCount = optimisticCount
        SlooshHaptics.like()

        do {
            let (liked, count) = try await repo.toggleLike(current)
            isLiked = liked
            list?.likesCount = count
        } catch {
            isLiked = previousLiked
            list?.likesCount = previousCount
            actionError = "Лайк не сохранён. Проверьте подключение и повторите попытку."
        }
    }

    private func forkToNewDraft() {
        guard var copy = list else { return }
        copy.id = "draft_\(UUID().uuidString)"
        copy.isDraft = true
        copy.authorId = AuthRepository.shared.currentUser?.id ?? ""
        copy.authorName = AuthRepository.shared.currentUser?.displayTitle ?? ""
        copy.authorTag = AuthRepository.shared.currentUser?.tag
        copy.authorAvatar = AuthRepository.shared.currentUser?.photoURL
        copy.createdAtMs = 0
        copy.updatedAtMs = 0
        copy.likesCount = nil
        copy.viewsCount = nil
        editorList = copy
    }
}
