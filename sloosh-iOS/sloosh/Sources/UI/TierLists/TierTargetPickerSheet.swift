import SwiftUI

/// Выбор целевого тир-листа для действия «В тир-лист» на карточке фильма.
/// Чисто нативный List: мои черновики + опубликованные, «+» создаёт новый
/// с этим фильмом уже в пуле.
struct TierTargetPickerSheet: View {
    let item: TierListItem
    var onDismiss: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var drafts: [TierList]
    @State private var mine: [TierList]
    @State private var isLoading: Bool
    @State private var isAdding = false
    @State private var newDraft: TierList?

    init(item: TierListItem, onDismiss: @escaping () -> Void) {
        self.item = item
        self.onDismiss = onDismiss
        let uid = AuthRepository.shared.currentUser?.id ?? ""
        let initialDrafts = TierListsRepository.shared.loadDrafts()
        let initialMine = TierListsRepository.shared.cachedLists(forAuthorId: uid)
        _drafts = State(initialValue: initialDrafts)
        _mine = State(initialValue: initialMine)
        _isLoading = State(initialValue: initialDrafts.isEmpty && initialMine.isEmpty)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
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
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(2)
                            Text("Добавится в «Не распределено»")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("Мои тир-листы") {
                    if isLoading && drafts.isEmpty && mine.isEmpty {
                        ProgressView()
                    } else if drafts.isEmpty && mine.isEmpty {
                        Text("Пока нет тир-листов — нажмите «+», чтобы создать")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(drafts) { draft in
                            targetRow(draft, badge: "Черновик")
                        }
                        ForEach(mine) { list in
                            targetRow(list, badge: nil)
                        }
                    }
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
            .navigationDestination(item: $newDraft) { draft in
                TierListEditorView(draft: draft, onPublished: { _ in onDismiss() }, onDismiss: { onDismiss() })
            }
            .navigationTitle("В тир-лист")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Отмена") { onDismiss() }
                        .foregroundStyle(.primary)
                        .tint(.primary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        var seeded = TierListsRepository.shared.makeDraft(title: "Новый тир-лист")
                        seeded.unranked.append(item)
                        // This is an explicit add-film action, unlike merely
                        // opening a blank editor or previewing a template.
                        TierListsRepository.shared.saveDraft(seeded)
                        newDraft = seeded
                    } label: {
                        Image(systemName: "plus")
                            .symbolRenderingMode(.monochrome)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                            .glassForeground()
                    }
                    .tint(.primary)
                    .accessibilityLabel("Новый тир-лист")
                }
            }
        }
        .disabled(isAdding)
        .interactiveDismissDisabled(isAdding)
        .tint(.primary)
        .presentationDragIndicator(.visible)
        .presentationBackground { Color.clear.glassEffect(in: .rect) }
        .task {
            drafts = TierListsRepository.shared.loadDrafts()
            let uid = AuthRepository.shared.currentUser?.id ?? ""
            mine = await TierListsRepository.shared.fetchLists(forAuthorId: uid, force: false)
            isLoading = false
        }
    }

    @ViewBuilder
    private func targetRow(_ list: TierList, badge: String?) -> some View {
        Button {
            guard !isAdding else { return }
            isAdding = true
            Task {
                defer { isAdding = false }
                do {
                    try await TierListsRepository.shared.addItem(item, to: list)
                    ToastManager.shared.show(
                        title: badge == "Черновик" ? "Добавлено в черновик" : "Добавлено в тир-лист",
                        subtitle: list.title,
                        icon: "checkmark.circle.fill",
                        iconColor: .primary,
                        duration: 2.5
                    )
                    onDismiss()
                } catch {
                    ToastManager.shared.show(
                        title: "Не удалось добавить",
                        subtitle: UserFacingError.message(for: error, fallback: "Проверьте подключение и повторите попытку."),
                        icon: "xmark.octagon.fill",
                        iconColor: .red,
                        duration: 3
                    )
                }
            }
        } label: {
            HStack(spacing: 12) {
                if let first = list.allItems.compactMap(\.resolvedPosterURL).first {
                    AsyncCachedImage(
                        url: URL(string: first),
                        placeholder: { Rectangle().fill(Color(UIColor.tertiarySystemFill)) },
                        content: { image in
                            Image(uiImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        },
                        fallback: { Rectangle().fill(Color(UIColor.tertiarySystemFill)) }
                    )
                    .frame(width: 36, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(UIColor.tertiarySystemFill))
                        .frame(width: 36, height: 52)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(list.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(TierTextFormatter.titlesCount(list.itemsCount))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if let badge {
                    Text(badge)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                }
            }
        }
    }
}
