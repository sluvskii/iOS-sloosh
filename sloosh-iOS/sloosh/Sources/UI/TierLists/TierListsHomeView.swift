import SwiftUI

/// Главная тир-листов: чистый нативный List без дублирующих кнопок создания,
/// с аккуратными превью-коллажами, shimmer-загрузкой и нативным swipe-удалением.
struct TierListsHomeView: View {
    @ObservedObject private var auth = AuthRepository.shared
    @StateObject private var repo = TierListsRepository.shared
    @State private var actionError: String?
    @State private var editorDraft: TierList?
    @State private var viewerList: TierList?
    @State private var myLists: [TierList]
    @State private var myDrafts: [TierList]
    @State private var isLoadingMine: Bool

    init() {
        let uid = AuthRepository.shared.currentUser?.id ?? ""
        let initialDrafts = TierListsRepository.shared.loadDrafts()
        let initialMine = TierListsRepository.shared.cachedLists(forAuthorId: uid)
        _myDrafts = State(initialValue: initialDrafts)
        _myLists = State(initialValue: initialMine)
        _isLoadingMine = State(initialValue: initialDrafts.isEmpty && initialMine.isEmpty)
    }

    private let previewPosterWidth: CGFloat = 30
    private let previewPosterHeight: CGFloat = 45
    private let previewPosterSpacing: CGFloat = 3
    private var previewTotalWidth: CGFloat {
        previewPosterWidth * 3 + previewPosterSpacing * 2
    }

    private var actionErrorBinding: Binding<Bool> {
        Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )
    }

    var body: some View {
        syncedList
            .alert("Не удалось выполнить действие", isPresented: actionErrorBinding) {
                Button("Понятно", role: .cancel) {}
            } message: {
                Text(actionError ?? "")
            }
            .navigationDestination(item: $editorDraft) { draft in
                editorDestination(draft)
            }
            .navigationDestination(item: $viewerList) { list in
                TierListViewerView(listId: list.id, initialList: list)
            }
    }

    private var styledList: some View {
        listContent
            .scrollIndicators(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .tint(.primary)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
    }

    private var syncedList: some View {
        styledList
            .task(id: auth.currentUser?.id) {
                await loadInitialForCurrentUser()
            }
            .onReceive(repo.$authorListsById) { map in
                syncMyListsFromAuthorMap(map)
            }
            .onReceive(repo.$publicLists) { lists in
                syncMyListsFromPublicFeed(lists)
            }
            .refreshable {
                await reload(force: true)
            }
    }

    private func loadInitialForCurrentUser() async {
        let uid = auth.currentUser?.id ?? ""
        let primedDrafts = repo.loadDrafts()
        let primedLists = repo.cachedLists(forAuthorId: uid)
        myDrafts = primedDrafts
        myLists = primedLists
        isLoadingMine = primedDrafts.isEmpty && primedLists.isEmpty
        await reload(force: false)
    }

    @ViewBuilder
    private func editorDestination(_ draft: TierList) -> some View {
        TierListEditorView(
            draft: draft,
            onPublished: { published in
                myLists.removeAll { $0.id == published.id }
                myLists.insert(published, at: 0)
                myDrafts = repo.loadDrafts()
                viewerList = published
            },
            onDismiss: {}
        )
        .onDisappear { myDrafts = repo.loadDrafts() }
    }

    @ViewBuilder
    private var listContent: some View {
        List {
            if let error = repo.lastError {
                Section {
                    Label(error, systemImage: "wifi.exclamationmark")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            myListsSection
            templatesSection
            popularSection
        }
    }

    @ViewBuilder
    private var myListsSection: some View {
        Section("Мои тир-листы") {
            if isLoadingMine && myDrafts.isEmpty && myLists.isEmpty {
                ForEach(0..<2, id: \.self) { _ in
                    skeletonRow
                }
            } else if myDrafts.isEmpty && myLists.isEmpty {
                emptyCreateRow
            } else {
                ForEach(myDrafts) { draft in
                    Button {
                        editorDraft = draft
                    } label: {
                        row(
                            title: draft.title,
                            detail: TierTextFormatter.titlesCount(draft.itemsCount),
                            badge: "Черновик",
                            posters: draft.allItems.compactMap(\.resolvedPosterURL)
                        )
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            repo.deleteDraft(id: draft.id)
                            withAnimation(.easeInOut(duration: 0.2)) {
                                myDrafts = repo.loadDrafts()
                            }
                        } label: {
                            Label("Удалить", systemImage: "trash")
                        }
                        .tint(.red)
                    }
                }

                ForEach(myLists) { list in
                    Button {
                        viewerList = list
                    } label: {
                        row(
                            title: list.title,
                            detail: TierTextFormatter.titlesCount(list.itemsCount),
                            likesCount: list.likesCount,
                            posters: list.allItems.compactMap(\.resolvedPosterURL)
                        )
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Task {
                                do {
                                    try await repo.deleteList(id: list.id)
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        myLists.removeAll { $0.id == list.id }
                                    }
                                } catch {
                                    actionError = "Не удалось удалить тир-лист. Повторите попытку."
                                }
                            }
                        } label: {
                            Label("Удалить", systemImage: "trash")
                        }
                        .tint(.red)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var emptyCreateRow: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            editorDraft = TierListsRepository.shared.makeDraft()
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(UIColor.tertiarySystemFill))
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                .frame(width: previewTotalWidth, height: previewPosterHeight)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Создать первый тир-лист")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    Text("Расставьте фильмы по уровням и сохраните картинку")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .tint(.primary)
    }

    @ViewBuilder
    private var templatesSection: some View {
        Section("Шаблоны") {
            if repo.templates.isEmpty && isLoadingMine {
                ForEach(0..<2, id: \.self) { _ in
                    skeletonRow
                }
            } else if repo.templates.isEmpty {
                Text("Шаблоны пока недоступны. Можно создать свой тир-лист.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(repo.templates) { template in
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        editorDraft = TierListsRepository.shared.makeDraft(from: template)
                    } label: {
                        row(
                            title: template.title,
                            detail: template.subtitle ?? TierTextFormatter.titlesCount(template.items.count),
                            posters: template.items.compactMap(\.resolvedPosterURL)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private var popularSection: some View {
        Section("Популярные") {
            let ranked = repo.rankLists(repo.publicLists)
            if ranked.isEmpty && isLoadingMine {
                ForEach(0..<3, id: \.self) { _ in
                    skeletonRow
                }
            } else if ranked.isEmpty {
                Text("Пока нет публичных тир-листов")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(ranked) { list in
                    Button {
                        viewerList = list
                    } label: {
                        row(
                            title: list.title,
                            detail: list.authorName,
                            likesCount: list.likesCount,
                            posters: list.allItems.compactMap(\.resolvedPosterURL)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            ToolbarScreenTitle("Тир-листы")
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                editorDraft = TierListsRepository.shared.makeDraft()
            } label: {
                Image(systemName: "plus")
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .tint(.primary)
            .accessibilityLabel("Новый тир-лист")
        }
    }

    private func syncMyListsFromAuthorMap(_ map: [String: [TierList]]) {
        guard let uid = auth.currentUser?.id, !uid.isEmpty,
              let updated = map[uid] else { return }
        myLists = updated
    }

    private func syncMyListsFromPublicFeed(_ lists: [TierList]) {
        guard let uid = auth.currentUser?.id, !uid.isEmpty else { return }
        if let authoritative = repo.authorListsById[uid] {
            myLists = authoritative
            return
        }
        let fresh = lists.filter { $0.authorId == uid }
        for list in fresh {
            if let i = myLists.firstIndex(where: { $0.id == list.id }) { myLists[i] = list }
            else { myLists.insert(list, at: 0) }
        }
    }

    private func reload(force: Bool = false) async {
        let userId = auth.currentUser?.id ?? ""
        myDrafts = repo.loadDrafts()
        async let publicTask = repo.fetchPublicLists(force: force)
        async let mineTask = repo.fetchLists(forAuthorId: userId, force: force)
        async let templatesTask = repo.fetchTemplates(force: force)
        _ = await publicTask
        let mine = await mineTask
        _ = await templatesTask
        guard !Task.isCancelled, userId == (auth.currentUser?.id ?? "") else { return }
        myLists = mine
        isLoadingMine = false
    }

    private var skeletonRow: some View {
        HStack(spacing: 12) {
            HStack(spacing: previewPosterSpacing) {
                ForEach(0..<3, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(UIColor.tertiarySystemFill))
                        .frame(width: previewPosterWidth, height: previewPosterHeight)
                        .shimmer()
                }
            }
            .frame(width: previewTotalWidth, height: previewPosterHeight)

            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(UIColor.tertiarySystemFill))
                    .frame(width: 140, height: 14)
                    .shimmer()
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color(UIColor.tertiarySystemFill))
                    .frame(width: 90, height: 11)
                    .shimmer()
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func row(
        title: String,
        detail: String,
        badge: String? = nil,
        likesCount: Int? = nil,
        posters: [String]
    ) -> some View {
        HStack(spacing: 12) {
            posterStrip(posters)
                .frame(width: previewTotalWidth, height: previewPosterHeight)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    if let badge {
                        Text(badge)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }

                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let likes = likesCount, likes > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "heart.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("\(likes)")
                                .font(.footnote.weight(.medium))
                                .monospacedDigit()
                        }
                        .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.quaternary)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func posterStrip(_ posters: [String]) -> some View {
        let preview = Array(posters.prefix(3))
        if preview.isEmpty {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(UIColor.tertiarySystemFill))
                .overlay(
                    Image(systemName: "list.star")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.tertiary)
                )
        } else {
            HStack(spacing: previewPosterSpacing) {
                ForEach(0..<3, id: \.self) { index in
                    if index < preview.count {
                        Color(UIColor.tertiarySystemFill)
                            .frame(width: previewPosterWidth, height: previewPosterHeight)
                            .overlay {
                                AsyncCachedImage(
                                    url: URL(string: preview[index]),
                                    placeholder: { Color.clear },
                                    content: { image in
                                        Image(uiImage: image)
                                            .resizable()
                                            .aspectRatio(contentMode: .fill)
                                    },
                                    fallback: { Color.clear }
                                )
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(UIColor.tertiarySystemFill).opacity(0.55))
                            .frame(width: previewPosterWidth, height: previewPosterHeight)
                    }
                }
            }
        }
    }
}
