import SwiftUI

/// Редактор тир-листа: чистая шапка с названием/описанием, доска с живым перетаскиванием
/// и сдвигом карточек, быстрая панель переноса по тапу, экспорт картинки прямо из черновика
/// и мгновенная публикация без дублирующей шторки.
struct TierListEditorView: View {
    let draft: TierList
    var onPublished: (TierList) -> Void
    var onDismiss: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var isTitleFocused: Bool

    @State private var title: String
    @State private var subtitle: String
    @State private var rows: [TierRow]
    @State private var unranked: [TierListItem]
    @State private var showAddSheet = false
    @State private var showExportSheet = false
    @State private var editingRow: TierRow?
    @State private var tappedItem: TierListItem?
    @State private var didPublish = false
    @State private var isPublishing = false
    @State private var isDraggingCard = false
    @State private var publishError: String?
    @State private var undoHistory: [TierEditorSnapshot] = []
    @State private var restoringSnapshot: TierEditorSnapshot?
    @State private var autosaveTask: Task<Void, Never>?
    @State private var autosaveState: TierDraftAutosaveState

    private enum TierEditorSheetDestination: Identifiable {
        case addMovies
        case exportImage
        case editRow(EditableRowBox)
        case itemActions(TierListItem)

        var id: String {
            switch self {
            case .addMovies: return "addMovies"
            case .exportImage: return "exportImage"
            case .editRow(let box): return "editRow_\(box.id)"
            case .itemActions(let item): return "itemActions_\(item.id)"
            }
        }
    }

    private var activeEditorSheet: Binding<TierEditorSheetDestination?> {
        Binding(
            get: {
                if let item = tappedItem { return .itemActions(item) }
                if let row = editingRow { return .editRow(EditableRowBox(row: row)) }
                if showExportSheet { return .exportImage }
                if showAddSheet { return .addMovies }
                return nil
            },
            set: { newValue in
                switch newValue {
                case .addMovies:
                    showExportSheet = false
                    editingRow = nil
                    tappedItem = nil
                    showAddSheet = true
                case .exportImage:
                    showAddSheet = false
                    editingRow = nil
                    tappedItem = nil
                    showExportSheet = true
                case .editRow(let box):
                    showAddSheet = false
                    showExportSheet = false
                    tappedItem = nil
                    editingRow = box.row
                case .itemActions(let item):
                    showAddSheet = false
                    showExportSheet = false
                    editingRow = nil
                    tappedItem = item
                case .none:
                    showAddSheet = false
                    showExportSheet = false
                    editingRow = nil
                    tappedItem = nil
                }
            }
        )
    }

    private var editSnapshot: TierEditorSnapshot {
        TierEditorSnapshot(title: title, subtitle: subtitle, rows: rows, unranked: unranked)
    }

    private var isEditingPublished: Bool {
        !draft.isDraftList && !draft.id.hasPrefix("draft_")
    }

    private var totalItemsCount: Int {
        rows.reduce(0) { $0 + $1.items.count } + unranked.count
    }

    private var rankedItemsCount: Int {
        rows.reduce(0) { $0 + $1.items.count }
    }

    init(draft: TierList, onPublished: @escaping (TierList) -> Void, onDismiss: @escaping () -> Void) {
        self.draft = draft
        self.onPublished = onPublished
        self.onDismiss = onDismiss
        _title = State(initialValue: draft.title)
        _subtitle = State(initialValue: draft.subtitle ?? "")
        let initialRows = draft.rows.isEmpty ? TierRow.defaultRows() : draft.rows
        _rows = State(initialValue: initialRows)
        _unranked = State(initialValue: draft.unranked)
        _autosaveState = State(initialValue: TierDraftAutosaveState(
            initial: TierEditorSnapshot(title: draft.title, subtitle: draft.subtitle ?? "", rows: initialRows, unranked: draft.unranked),
            wasStored: TierListsRepository.shared.loadDrafts().contains { $0.id == draft.id }
        ))
    }

    private var draftSnapshot: TierList {
        var list = draft
        list.title = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Без названия" : title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSub = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        list.subtitle = trimmedSub.isEmpty ? nil : trimmedSub
        list.rows = rows
        list.unranked = unranked
        return list
    }

    var body: some View {
        editorContent
            .disabled(isPublishing)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .tint(.primary)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    ToolbarScreenTitle(isEditingPublished ? "Правка" : "Редактор")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        performUndo()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .symbolRenderingMode(.monochrome)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                            .glassForeground(isEnabled: !(undoHistory.isEmpty || isDraggingCard || isPublishing))
                    }
                    .tint(.primary)
                    .disabled(undoHistory.isEmpty || isDraggingCard || isPublishing)
                    .accessibilityLabel("Отменить изменение")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showAddSheet = true
                        } label: {
                            Label("Добавить фильмы", systemImage: "plus.rectangle.on.rectangle")
                        }
                        Button {
                            addNewRow()
                        } label: {
                            Label("Добавить уровень", systemImage: "rectangle.stack.badge.plus")
                        }
                        if totalItemsCount > 0 {
                            Button {
                                showExportSheet = true
                            } label: {
                                Label("Сохранить картинку", systemImage: "photo")
                            }
                        }
                        if rankedItemsCount > 0 {
                            Divider()
                            Button(role: .destructive) {
                                resetAllToPool()
                            } label: {
                                Label {
                                    Text("Вернуть всё в пул")
                                        .foregroundStyle(Color.red)
                                } icon: {
                                    Image(systemName: "arrow.counterclockwise")
                                        .foregroundStyle(Color.red)
                                }
                            }
                            .foregroundStyle(Color.red)
                            .tint(.red)
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .symbolRenderingMode(.monochrome)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                            .glassForeground(isEnabled: !(isDraggingCard || isPublishing))
                    }
                    .tint(.primary)
                    .disabled(isDraggingCard || isPublishing)
                    .accessibilityLabel("Ещё действия")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await publish() }
                    } label: {
                        if isPublishing {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.primary)
                        } else {
                            Text(isEditingPublished ? "Сохранить" : "Опубликовать")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                    }
                    .tint(.primary)
                    .disabled(isPublishing || isDraggingCard)
                }
            }
            .onDisappear { autosaveTask?.cancel(); autosaveDraft() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { autosaveTask?.cancel(); autosaveDraft() }
            }
            .onChange(of: editSnapshot) { old, new in
                if restoringSnapshot == new {
                    restoringSnapshot = nil
                } else {
                    undoHistory.append(old)
                    if undoHistory.count > 30 { undoHistory.removeFirst() }
                }
                scheduleAutosave()
            }
            .sheet(item: activeEditorSheet) { sheet in
                switch sheet {
                case .addMovies:
                    addSheet
                case .exportImage:
                    TierListExportSheet(
                        list: draftSnapshot,
                        authorName: AuthRepository.shared.currentUser?.displayTitle ?? draft.authorName
                    )
                case .editRow(let box):
                    rowEditSheet(box: box)
                case .itemActions(let item):
                    TierItemQuickActionSheet(
                        item: item,
                        rows: rows,
                        currentRowId: currentRowId(for: item),
                        onMoveToRow: { rowId in
                            moveItem(item, toRowId: rowId)
                            tappedItem = nil
                        },
                        onMoveToPool: {
                            moveItemToPool(item)
                            tappedItem = nil
                        },
                        onOpenDetails: {
                            tappedItem = nil
                            openDetails(item)
                        },
                        onRemove: {
                            removeItem(item)
                            tappedItem = nil
                        }
                    )
                    .presentationDetents([.height(292)])
                    .presentationDragIndicator(.visible)
                    .presentationBackground { Color.clear.glassEffect(in: .rect) }
                }
            }
            .alert("Не удалось опубликовать", isPresented: Binding(get: { publishError != nil }, set: { if !$0 { publishError = nil } })) {
                Button("Понятно", role: .cancel) {}
            } message: {
                Text(publishError ?? "")
            }
    }

    // MARK: - Контент редактора

    @ViewBuilder
    private var editorContent: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerInputSection
                    boardSection(scrollProxy: scrollProxy)
                    addRowButton

                    if totalItemsCount > 0 && rankedItemsCount == 0 {
                        HStack(spacing: 6) {
                            Image(systemName: "hand.draw")
                                .font(.caption)
                            Text("Удерживайте постер для переноса или коснитесь для быстрого выбора уровня")
                                .font(.caption)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 18)
                    }
                }
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            .scrollEdgeEffectStyle(.soft, for: .all)
            .scrollDisabled(isDraggingCard)
        }
    }

    @ViewBuilder
    private var headerInputSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Название тир-листа", text: $title)
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
                .focused($isTitleFocused)
                .textInputAutocapitalization(.sentences)
                .submitLabel(.next)

            Divider()
                .opacity(0.35)

            TextField("Описание (необязательно)", text: $subtitle, axis: .vertical)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1...3)
                .textInputAutocapitalization(.sentences)
                .submitLabel(.done)

            if totalItemsCount > 0 {
                HStack(spacing: 6) {
                    if unranked.isEmpty {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.primary)
                        Text("Все \(TierTextFormatter.titlesCount(totalItemsCount)) распределены")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Распределено \(rankedItemsCount) из \(totalItemsCount)")
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .id("__top__")
    }

    @ViewBuilder
    private func boardSection(scrollProxy: ScrollViewProxy) -> some View {
        TierListBoardView(
            mode: .edit,
            rows: $rows,
            unranked: $unranked,
            isDraggingActive: $isDraggingCard,
            onTapItem: { item in tappedItem = item },
            onTapRow: { row in editingRow = row },
            onAddMovies: { showAddSheet = true },
            onScrollRequest: { targetId in
                withAnimation(.easeInOut(duration: 0.28)) {
                    scrollProxy.scrollTo(targetId, anchor: .center)
                }
            }
        )
    }

    @ViewBuilder
    private var addRowButton: some View {
        Button {
            addNewRow()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.subheadline.weight(.semibold))
                Text("Добавить уровень")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(UIColor.secondarySystemGroupedBackground))
            )
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
    }

    // MARK: - Шторки

    @ViewBuilder
    private var addSheet: some View {
        TierItemPickerSheet(
            existingIds: Set((rows.flatMap(\.items) + unranked).map(\.mediaId)),
            onAdd: { items in
                var known = Set(unranked.map(\.mediaId))
                rows.forEach { row in row.items.forEach { known.insert($0.mediaId) } }
                let fresh = items.filter { !known.contains($0.mediaId) }
                withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                    unranked.append(contentsOf: fresh)
                }
                SlooshHaptics.action()
            },
            onDismiss: { showAddSheet = false }
        )
    }

    @ViewBuilder
    private func rowEditSheet(box: EditableRowBox) -> some View {
        let index = rows.firstIndex(where: { $0.id == box.row.id }) ?? 0
        TierRowEditSheet(
            row: box.row,
            canDelete: rows.count > 1,
            canMoveUp: index > 0,
            canMoveDown: index < rows.count - 1,
            onSave: { updated, deleted, moveDirection in
                applyRowEdit(updated: updated, deleted: deleted, move: moveDirection)
                editingRow = nil
            }
        )
    }

    // MARK: - Публикация (в 1 тап, без лишней дублирующей шторки)

    private func publish() async {
        guard !isPublishing else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)

        guard draft.authorId == (AuthRepository.shared.currentUser?.id ?? "") else {
            publishError = "Аккаунт изменился. Откройте редактор заново."
            return
        }
        if let message = TierBoardPolicy.validationMessage(
            title: title,
            subtitle: subtitle,
            rows: rows,
            items: rows.flatMap(\.items) + unranked
        ) {
            if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                isTitleFocused = true
            }
            publishError = message
            return
        }

        isPublishing = true
        publishError = nil
        autosaveTask?.cancel()
        do {
            if let published = try await TierListsRepository.shared.publish(draftSnapshot) {
                didPublish = true
                autosaveTask?.cancel()
                deleteDraftLocally()
                SlooshHaptics.success()
                onPublished(published)
                dismiss()
            } else {
                publishError = "Нужно войти в аккаунт"
            }
        } catch {
            publishError = UserFacingError.message(for: error, fallback: "Не удалось опубликовать тир-лист. Попробуйте позже.")
        }
        isPublishing = false
    }

    // MARK: - Перемещение и действия

    private func performUndo() {
        guard let previous = undoHistory.popLast() else { return }
        SlooshHaptics.selection()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.84)) {
            restoringSnapshot = previous
            title = previous.title
            subtitle = previous.subtitle
            rows = previous.rows
            unranked = previous.unranked
        }
    }

    private func currentRowId(for item: TierListItem) -> String {
        for row in rows where row.items.contains(where: { $0.mediaId == item.mediaId }) {
            return row.id
        }
        return TierBoardPolicy.pool
    }

    private func moveItem(_ item: TierListItem, toRowId: String) {
        withAnimation(.spring(response: 0.38, dampingFraction: 0.76)) {
            let destinationCount = rows.first(where: { $0.id == toRowId })?.items.count ?? 0
            TierBoardPolicy.move(item.mediaId, to: toRowId, at: destinationCount, rows: &rows, unranked: &unranked)
        }
        SlooshHaptics.land()
    }

    private func moveItemToPool(_ item: TierListItem) {
        withAnimation(.spring(response: 0.38, dampingFraction: 0.76)) {
            TierBoardPolicy.move(item.mediaId, to: TierBoardPolicy.pool, at: unranked.count, rows: &rows, unranked: &unranked)
        }
        SlooshHaptics.land()
    }

    private func removeItem(_ item: TierListItem) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            for index in rows.indices { rows[index].items.removeAll { $0.mediaId == item.mediaId } }
            unranked.removeAll { $0.mediaId == item.mediaId }
        }
        SlooshHaptics.destructive()
    }

    private func resetAllToPool() {
        let ranked = rows.flatMap(\.items)
        guard !ranked.isEmpty else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            for i in rows.indices { rows[i].items.removeAll() }
            unranked.insert(contentsOf: ranked, at: 0)
        }
        SlooshHaptics.destructive()
    }

    private func addNewRow() {
        let label = suggestNextRowLabel()
        let color = TierRowPalette.colors[rows.count % TierRowPalette.colors.count].hex
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            rows.append(TierRow(
                id: UUID().uuidString,
                label: label,
                colorHex: color,
                items: []
            ))
        }
        SlooshHaptics.action()
    }

    private func suggestNextRowLabel() -> String {
        let candidates = ["S", "A", "B", "C", "D", "E", "F"]
        let existing = Set(rows.map { $0.label.trimmingCharacters(in: .whitespaces).uppercased() })
        for candidate in candidates {
            if !existing.contains(candidate) {
                return candidate
            }
        }
        return "Ур. \(rows.count + 1)"
    }

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            autosaveDraft()
        }
    }

    private func autosaveDraft() {
        guard draft.authorId == (AuthRepository.shared.currentUser?.id ?? "") else { return }
        switch autosaveState.action(for: editSnapshot, didPublish: didPublish) {
        case .none: break
        case .save: TierListsRepository.shared.saveDraft(draftSnapshot)
        case .delete: deleteDraftLocally()
        }
    }

    private func deleteDraftLocally() {
        TierListsRepository.shared.deleteDraft(id: draft.id)
    }

    private func openDetails(_ item: TierListItem) {
        autosaveDraft()
        if let url = URL(string: "sloosh://details?id=\(item.mediaId)") {
            DeepLinkManager.shared.handleURL(url)
        }
        dismiss()
    }

    private func applyRowEdit(updated: TierRow, deleted: Bool, move: Int) {
        guard let index = rows.firstIndex(where: { $0.id == updated.id }) else { return }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            if deleted {
                if rows.count > 1 {
                    unranked.append(contentsOf: rows[index].items)
                    rows.remove(at: index)
                }
            } else {
                rows[index] = updated
                let newIndex = index + move
                if move != 0, rows.indices.contains(newIndex) {
                    rows.swapAt(index, newIndex)
                }
            }
        }
    }
}

private struct EditableRowBox: Identifiable {
    let row: TierRow
    var id: String { row.id }
}

// MARK: - Быстрая панель переноса и действий с карточкой (1 тап вместо длинного списка)

private struct TierItemQuickActionSheet: View {
    let item: TierListItem
    let rows: [TierRow]
    let currentRowId: String
    let onMoveToRow: (String) -> Void
    let onMoveToPool: () -> Void
    let onOpenDetails: () -> Void
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // Заголовок с постером
            HStack(spacing: 12) {
                AsyncCachedImage(
                    url: item.resolvedPosterURL.flatMap { URL(string: $0) },
                    placeholder: { Rectangle().fill(Color(UIColor.tertiarySystemFill)) },
                    content: { image in
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    },
                    fallback: { Rectangle().fill(Color(UIColor.tertiarySystemFill)) }
                )
                .frame(width: 44, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if let year = item.year {
                        Text(String(year))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)

            // Горизонтальный ряд цветных чипов уровней для переноса в 1 тап
            VStack(alignment: .leading, spacing: 8) {
                Text("Перенести в уровень")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(rows) { row in
                            let isCurrent = row.id == currentRowId
                            Button {
                                guard !isCurrent else { return }
                                onMoveToRow(row.id)
                            } label: {
                                TierChipBadge(
                                    label: row.label,
                                    colorHex: row.colorHex,
                                    fontSize: 15,
                                    cornerRadius: 12,
                                    horizontalPadding: 12,
                                    isEmphasized: isCurrent
                                )
                                .frame(minWidth: 52, minHeight: 42)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(isCurrent ? Color.primary.opacity(0.65) : .clear, lineWidth: 1.5)
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        if currentRowId != TierBoardPolicy.pool {
                            Button {
                                onMoveToPool()
                            } label: {
                                Text("В пул")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 42)
                                    .background(Color(UIColor.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }

            // Нижние действия
            HStack(spacing: 10) {
                Button {
                    onOpenDetails()
                } label: {
                    Label("Подробнее", systemImage: "info.circle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .glassForeground()
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .contentShape(.capsule)
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
                .buttonStyle(.glassPress)

                Button(role: .destructive) {
                    onRemove()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "trash")
                        Text("Убрать")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.red)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(Color.red.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .tint(.red)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
    }
}

// MARK: - Настройка уровня (превью чипа, цвет, порядок, удаление)

struct TierRowEditSheet: View {
    let row: TierRow
    let canDelete: Bool
    var canMoveUp: Bool = true
    var canMoveDown: Bool = true
    var onSave: (TierRow, Bool, Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var label: String
    @State private var colorHex: String

    init(
        row: TierRow,
        canDelete: Bool,
        canMoveUp: Bool = true,
        canMoveDown: Bool = true,
        onSave: @escaping (TierRow, Bool, Int) -> Void
    ) {
        self.row = row
        self.canDelete = canDelete
        self.canMoveUp = canMoveUp
        self.canMoveDown = canMoveDown
        self.onSave = onSave
        _label = State(initialValue: row.label)
        _colorHex = State(initialValue: row.colorHex)
    }

    private var previewRow: TierRow {
        TierRow(id: row.id, label: label.isEmpty ? row.label : label, colorHex: colorHex, items: row.items)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        TierChipBadge(
                            label: previewRow.label,
                            colorHex: previewRow.colorHex,
                            fontSize: 19,
                            cornerRadius: 11,
                            isEmphasized: true
                        )
                        .frame(width: 52, height: 64)

                        TextField("Например S, Шедевры, Провал", text: $label)
                            .font(.body.weight(.medium))
                            .textInputAutocapitalization(.sentences)
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Название уровня")
                }

                Section("Цвет") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 48), spacing: 10)], spacing: 10) {
                        ForEach(TierRowPalette.colors, id: \.hex) { palette in
                            let isSelected = TierRowPalette.displayHex(for: colorHex) == palette.hex.uppercased()
                            Button {
                                colorHex = palette.hex
                                SlooshHaptics.selection()
                            } label: {
                                TierChipBadge(
                                    label: isSelected ? "✓" : "",
                                    colorHex: palette.hex,
                                    fontSize: 16,
                                    cornerRadius: 11,
                                    isEmphasized: isSelected
                                )
                                .frame(height: 44)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .strokeBorder(isSelected ? Color.primary.opacity(0.65) : .clear, lineWidth: 1.5)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("Порядок") {
                    Button {
                        onSave(previewRow, false, -1)
                        dismiss()
                    } label: {
                        Label {
                            Text("Поднять выше")
                        } icon: {
                            Image(systemName: "arrow.up")
                                .foregroundStyle(canMoveUp ? Color.primary : Color(UIColor.tertiaryLabel))
                        }
                    }
                    .foregroundStyle(canMoveUp ? Color.primary : Color(UIColor.tertiaryLabel))
                    .disabled(!canMoveUp)

                    Button {
                        onSave(previewRow, false, 1)
                        dismiss()
                    } label: {
                        Label {
                            Text("Опустить ниже")
                        } icon: {
                            Image(systemName: "arrow.down")
                                .foregroundStyle(canMoveDown ? Color.primary : Color(UIColor.tertiaryLabel))
                        }
                    }
                    .foregroundStyle(canMoveDown ? Color.primary : Color(UIColor.tertiaryLabel))
                    .disabled(!canMoveDown)
                }

                if canDelete {
                    Section {
                        Button(role: .destructive) {
                            onSave(row, true, 0)
                            dismiss()
                        } label: {
                            Label {
                                Text("Удалить уровень")
                                    .foregroundStyle(Color.red)
                            } icon: {
                                Image(systemName: "trash")
                                    .foregroundStyle(Color.red)
                            }
                        }
                        .foregroundStyle(Color.red)
                        .tint(.red)
                    } footer: {
                        if !row.items.isEmpty {
                            Text("Фильмы из этого уровня перенесутся в «Не распределено».")
                        }
                    }
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
            .navigationTitle("Уровень")
            .navigationBarTitleDisplayMode(.inline)
            .tint(.primary)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Отмена") { dismiss() }
                        .foregroundStyle(.primary)
                        .tint(.primary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Сохранить") {
                        onSave(previewRow, false, 0)
                        dismiss()
                    }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .tint(.primary)
                    .disabled(label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDragIndicator(.visible)
        .presentationBackground { Color.clear.glassEffect(in: .rect) }
    }
}
