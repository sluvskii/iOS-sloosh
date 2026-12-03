import SwiftUI
import UIKit

// MARK: - Геометрия доски в глобальных координатах окна

struct BoardRowGeometry: Equatable {
    let rowId: String
    let frame: CGRect
}

struct BoardGridGeometry: Equatable {
    let rowId: String
    let frame: CGRect
}

struct BoardItemGeometry: Equatable {
    let mediaId: String
    let rowId: String
    let index: Int
    let frame: CGRect
}

struct BoardRowGeometryKey: PreferenceKey {
    static var defaultValue: [BoardRowGeometry] = []
    static func reduce(value: inout [BoardRowGeometry], nextValue: () -> [BoardRowGeometry]) {
        value.append(contentsOf: nextValue())
    }
}

struct BoardGridGeometryKey: PreferenceKey {
    static var defaultValue: [BoardGridGeometry] = []
    static func reduce(value: inout [BoardGridGeometry], nextValue: () -> [BoardGridGeometry]) {
        value.append(contentsOf: nextValue())
    }
}

struct BoardItemGeometryKey: PreferenceKey {
    static var defaultValue: [BoardItemGeometry] = []
    static func reduce(value: inout [BoardItemGeometry], nextValue: () -> [BoardItemGeometry]) {
        value.append(contentsOf: nextValue())
    }
}

struct BoardPlaceholderFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

private enum BoardGridSlot: Identifiable {
    case item(TierListItem)
    case placeholder(String)

    var id: String {
        switch self {
        case .item(let item): return item.mediaId
        case .placeholder(let token): return "__placeholder_\(token)"
        }
    }
}

/// Флагманская доска тир-листа в стиле Apple TV+ / Liquid Glass:
/// - Адаптивная 4-колоночная сетка без пустых зазоров на любом iPhone.
/// - Единый UIKit-распознаватель перетаскивания (0.18 с): скролл и тапы не конфликтуют,
///   а перестановка слотов внутри ForEach никогда не обрывает жест.
/// - Живое расступание соседних карточек (live gap shifting) с 0% дрожания по детерминированной сетке.
/// - Плавный аппаратный автоскролл (CADisplayLink) и пружинное приземление карточки точно в слот.
struct TierListBoardView: View {
    enum Mode { case edit, view }
    @ObservedObject private var artwork = MediaOverridesRepository.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let mode: Mode
    @Binding var rows: [TierRow]
    @Binding var unranked: [TierListItem]
    @Binding var isDraggingActive: Bool
    var onTapItem: ((TierListItem) -> Void)?
    var onTapRow: ((TierRow) -> Void)?
    var onAddMovies: (() -> Void)?
    var onOpenDetails: ((TierListItem) -> Void)?
    var onScrollRequest: ((String) -> Void)?

    init(
        mode: Mode,
        rows: Binding<[TierRow]>,
        unranked: Binding<[TierListItem]>,
        isDraggingActive: Binding<Bool> = .constant(false),
        onTapItem: ((TierListItem) -> Void)? = nil,
        onTapRow: ((TierRow) -> Void)? = nil,
        onAddMovies: (() -> Void)? = nil,
        onOpenDetails: ((TierListItem) -> Void)? = nil,
        onScrollRequest: ((String) -> Void)? = nil
    ) {
        self.mode = mode
        self._rows = rows
        self._unranked = unranked
        self._isDraggingActive = isDraggingActive
        self.onTapItem = onTapItem
        self.onTapRow = onTapRow
        self.onAddMovies = onAddMovies
        self.onOpenDetails = onOpenDetails
        self.onScrollRequest = onScrollRequest
    }

    // MARK: - Состояние перетаскивания

    @State private var rowGeometries: [BoardRowGeometry] = []
    @State private var gridGeometries: [BoardGridGeometry] = []
    @State private var itemGeometries: [BoardItemGeometry] = []
    @State private var placeholderGlobalFrame: CGRect = .zero
    @State private var boardGlobalFrame: CGRect = .zero
    @State private var boardWidth: CGFloat = UIScreen.main.bounds.width

    @State private var activeDraggedItem: TierListItem?
    @State private var draggedFromRowId: String?
    @State private var draggedFromIndex: Int = 0
    @State private var targetRowId: String?
    @State private var targetIndex: Int = 0
    @State private var dragLocation: CGPoint = .zero
    @State private var lastDragWindowPoint: CGPoint = .zero
    @State private var grabOffset: CGPoint = .zero
    @State private var isDragging = false
    @State private var isLanding = false
    @State private var landingTask: Task<Void, Never>?

    // MARK: - Адаптивные пропорции доски (единые 16pt отступы и ровные 4 колонки)

    private let outerHorizontalPadding: CGFloat = 16
    private let rowInnerPadding: CGFloat = 8
    private let chipWidth: CGFloat = 48
    private let chipToGridSpacing: CGFloat = 10
    private let itemSpacing: CGFloat = 6
    private let columnsCount: Int = 4

    private var posterWidth: CGFloat {
        let rowContentWidth = max(240, boardWidth - outerHorizontalPadding * 2 - rowInnerPadding * 2)
        let gridWidth = max(180, rowContentWidth - chipWidth - chipToGridSpacing)
        let raw = floor((gridWidth - itemSpacing * CGFloat(columnsCount - 1)) / CGFloat(columnsCount))
        return min(84, max(54, raw))
    }

    private var posterHeight: CGFloat {
        round(posterWidth * 1.48)
    }

    private var isInteracting: Bool {
        isDragging || isLanding
    }

    var body: some View {
        boardStack
            .onPreferenceChange(BoardRowGeometryKey.self) { rowGeometries = $0 }
            .onPreferenceChange(BoardGridGeometryKey.self) { gridGeometries = $0 }
            .onPreferenceChange(BoardItemGeometryKey.self) { itemGeometries = $0 }
            .onPreferenceChange(BoardPlaceholderFrameKey.self) { placeholderGlobalFrame = $0 }
            .overlay { draggedCardOverlay }
            .background(
                GeometryReader { geo in
                    let frame = geo.frame(in: .global)
                    Color.clear
                        .onAppear {
                            boardGlobalFrame = frame
                            if frame.width > 100 { boardWidth = frame.width }
                        }
                        .onChange(of: frame) { _, newFrame in
                            boardGlobalFrame = newFrame
                            if newFrame.width > 100 { boardWidth = newFrame.width }
                            if isDragging && lastDragWindowPoint != .zero {
                                dragLocation = CGPoint(
                                    x: lastDragWindowPoint.x - newFrame.minX - grabOffset.x,
                                    y: lastDragWindowPoint.y - newFrame.minY - grabOffset.y
                                )
                            }
                        }
                }
            )
            .background {
                if mode == .edit {
                    BoardDragGestureHost(
                        onHitTestItem: { windowPoint in
                            hitTestItem(at: windowPoint)
                        },
                        onLift: { item, sourceRowId, windowPoint in
                            startDragging(item: item, sourceRowId: sourceRowId, windowPoint: windowPoint)
                        },
                        onMove: { windowPoint in
                            handleDragMoved(windowPoint: windowPoint)
                        },
                        onDrop: {
                            commitMove()
                        },
                        onCancel: {
                            cancelDrag()
                        }
                    )
                    .allowsHitTesting(false)
                }
            }
            .tint(.primary)
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { cancelDragImmediately() }
            }
            .onDisappear { cancelDragImmediately() }
    }

    // MARK: - Структура доски

    @ViewBuilder
    private var boardStack: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach($rows) { $row in
                tierRow(row)
            }
            if mode == .edit || !unranked.isEmpty {
                poolRow
                    .padding(.top, 6)
            }
        }
        .padding(.horizontal, outerHorizontalPadding)
    }

    // MARK: - Строка уровня

    @ViewBuilder
    private func tierRow(_ row: TierRow) -> some View {
        let isHighlighted = isDragging && targetRowId == row.id
        let tierColor = row.color
        let slots = displayedSlots(for: row.id, sourceItems: row.items)

        HStack(alignment: .top, spacing: chipToGridSpacing) {
            chip(row: row, isHighlighted: isHighlighted)
            itemsGrid(rowId: row.id, slots: slots, accentColor: tierColor)
        }
        .padding(rowInnerPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(isHighlighted ? tierColor.opacity(0.08) : .clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isHighlighted ? tierColor.opacity(0.6) : Color(UIColor.separator).opacity(0.28),
                    lineWidth: isHighlighted ? 1.5 : 0.5
                )
        )
        .animation(.easeOut(duration: 0.18), value: isHighlighted)
        .id(row.id)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: BoardRowGeometryKey.self,
                    value: [BoardRowGeometry(rowId: row.id, frame: geo.frame(in: .global))]
                )
            }
        )
    }

    // MARK: - Бейдж уровня

    private func chip(row: TierRow, isHighlighted: Bool) -> some View {
        let tierColor = row.color
        let textColor: Color = row.isLightColor ? Color.black.opacity(0.84) : .white

        return Button {
            if mode == .edit {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onTapRow?(row)
            }
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [tierColor, tierColor.opacity(0.86)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )

                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.white.opacity(row.isLightColor ? 0.25 : 0.16), lineWidth: 0.5)

                Text(row.label)
                    .font(.system(size: 19, weight: .heavy))
                    .foregroundStyle(textColor)
                    .minimumScaleFactor(0.38)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 4)
            }
            .frame(width: chipWidth, height: posterHeight)
            .scaleEffect(isHighlighted ? 1.03 : 1.0)
            .shadow(color: tierColor.opacity(isHighlighted ? 0.35 : 0.16), radius: isHighlighted ? 6 : 2, x: 0, y: 1)
        }
        .buttonStyle(.plain)
        .disabled(mode != .edit)
        .accessibilityLabel("Уровень \(row.label)")
        .accessibilityHint(mode == .edit ? "Настроить название, цвет и порядок" : "")
    }

    // MARK: - Сетка постеров с живым сдвигом

    private func displayedSlots(for rowId: String, sourceItems: [TierListItem]) -> [BoardGridSlot] {
        guard isInteracting, let dragged = activeDraggedItem else {
            return sourceItems.map { .item($0) }
        }
        var slots: [BoardGridSlot] = sourceItems
            .filter { $0.mediaId != dragged.mediaId }
            .map { .item($0) }
        if targetRowId == rowId {
            let safeIdx = min(max(0, targetIndex), slots.count)
            slots.insert(.placeholder(dragged.mediaId), at: safeIdx)
        }
        return slots
    }

    @ViewBuilder
    private func itemsGrid(rowId: String, slots: [BoardGridSlot], accentColor: Color) -> some View {
        TierFlowLayout(horizontalSpacing: itemSpacing, verticalSpacing: itemSpacing, minHeight: posterHeight) {
            if slots.isEmpty {
                Color.clear
                    .frame(maxWidth: .infinity, minHeight: posterHeight)
                    .contentShape(Rectangle())
            } else {
                ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                    switch slot {
                    case .item(let item):
                        itemCell(item: item, sourceRowId: rowId, index: index)
                    case .placeholder:
                        dropSlotPlaceholder(accentColor: accentColor)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: posterHeight, alignment: .topLeading)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.80), value: slots.map(\.id))
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: BoardGridGeometryKey.self,
                    value: [BoardGridGeometry(rowId: rowId, frame: geo.frame(in: .global))]
                )
            }
        )
    }

    @ViewBuilder
    private func dropSlotPlaceholder(accentColor: Color) -> some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(accentColor.opacity(isLanding ? 0.04 : 0.14))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        accentColor.opacity(isLanding ? 0.15 : 0.65),
                        style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                    )
            )
            .frame(width: posterWidth, height: posterHeight)
            .background(
                GeometryReader { geo in
                    Color.clear.preference(
                        key: BoardPlaceholderFrameKey.self,
                        value: geo.frame(in: .global)
                    )
                }
            )
            .allowsHitTesting(false)
            .transition(.scale(scale: 0.86).combined(with: .opacity))
    }

    // MARK: - Ячейка постера

    @ViewBuilder
    private func itemCell(item: TierListItem, sourceRowId: String, index: Int) -> some View {
        itemCard(item: item, isLifted: false)
            .frame(width: posterWidth, height: posterHeight)
            .background(
                GeometryReader { geo in
                    Color.clear.preference(
                        key: BoardItemGeometryKey.self,
                        value: [BoardItemGeometry(
                            mediaId: item.mediaId,
                            rowId: sourceRowId,
                            index: index,
                            frame: geo.frame(in: .global)
                        )]
                    )
                }
            )
            .contentShape(Rectangle())
            .onTapGesture {
                guard !isInteracting else { return }
                if mode == .edit {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onTapItem?(item)
                } else {
                    onOpenDetails?(item)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.title)
            .accessibilityHint(mode == .edit ? "Выбрать уровень или удержать для переноса" : "Открыть фильм")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                if mode == .edit { onTapItem?(item) } else { onOpenDetails?(item) }
            }
    }

    // MARK: - Карточка фильма

    @ViewBuilder
    private func itemCard(item: TierListItem, isLifted: Bool) -> some View {
        AsyncCachedImage(
            url: item.resolvedPosterURL.flatMap { URL(string: $0) },
            placeholder: {
                Rectangle().fill(Color(UIColor.tertiarySystemFill))
            },
            content: { image in
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            },
            fallback: {
                ZStack {
                    Rectangle().fill(Color(UIColor.tertiarySystemFill))
                    Text(item.title)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(4)
                }
            }
        )
        .frame(width: posterWidth, height: posterHeight)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    isLifted ? Color.white.opacity(0.45) : Color.white.opacity(0.08),
                    lineWidth: isLifted ? 1.2 : 0.5
                )
        )
        .shadow(
            color: Color.black.opacity(isLifted ? 0.36 : 0.14),
            radius: isLifted ? 16 : 3,
            x: 0,
            y: isLifted ? 10 : 1
        )
    }

    // MARK: - Пул «Не распределено» (без дублирования кнопок добавления)

    private var poolRow: some View {
        let isHighlighted = isDragging && targetRowId == TierBoardPolicy.pool
        let slots = displayedSlots(for: TierBoardPolicy.pool, sourceItems: unranked)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("Не распределено")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    if !unranked.isEmpty {
                        Text("\(unranked.count)")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color(UIColor.tertiarySystemFill), in: Capsule())
                    }
                }

                Spacer()

                // Кнопка «Добавить» в заголовке показывается только когда в пуле уже есть фильмы —
                // при пустом пуле единственной кнопкой выступает карточка приглашения ниже.
                if mode == .edit && !unranked.isEmpty {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onAddMovies?()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 12, weight: .bold))
                            Text("Добавить")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.primary)
                        .glassForeground()
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .contentShape(.capsule)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.glassPress)
                }
            }
            .padding(.horizontal, 2)

            if slots.isEmpty && mode == .edit {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onAddMovies?()
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(Color(UIColor.tertiarySystemFill))
                                .frame(width: 40, height: 40)
                            Image(systemName: "plus")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.primary)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Добавить фильмы")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("Поиск, избранное и подборки")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 74)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color(UIColor.secondarySystemGroupedBackground))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(
                                isHighlighted ? Color.slooshAccent.opacity(0.6) : Color(UIColor.separator).opacity(0.32),
                                style: StrokeStyle(lineWidth: isHighlighted ? 1.5 : 1, dash: isHighlighted ? [] : [5, 4])
                            )
                    )
                }
                .buttonStyle(.plain)
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: BoardGridGeometryKey.self,
                            value: [BoardGridGeometry(rowId: TierBoardPolicy.pool, frame: geo.frame(in: .global))]
                        )
                    }
                )
            } else {
                HStack(alignment: .top, spacing: chipToGridSpacing) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color(UIColor.tertiarySystemFill))
                        Text("?")
                            .font(.system(size: 19, weight: .heavy))
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: chipWidth, height: posterHeight)

                    itemsGrid(rowId: TierBoardPolicy.pool, slots: slots, accentColor: .secondary)
                }
                .padding(rowInnerPadding)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(UIColor.secondarySystemGroupedBackground).opacity(0.75))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            isHighlighted ? Color.primary.opacity(0.45) : Color(UIColor.separator).opacity(0.28),
                            lineWidth: isHighlighted ? 1.5 : 0.5
                        )
                )
                .animation(.easeOut(duration: 0.18), value: isHighlighted)
                .id(TierBoardPolicy.pool)
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: BoardRowGeometryKey.self,
                    value: [BoardRowGeometry(rowId: TierBoardPolicy.pool, frame: geo.frame(in: .global))]
                )
            }
        )
    }

    // MARK: - Поднятая карточка под пальцем (0° наклон, плавное приземление, Liquid Glass-индикатор сверху)

    @ViewBuilder
    private var draggedCardOverlay: some View {
        if isInteracting, let item = activeDraggedItem {
            let liftedScale: CGFloat = isLanding ? 1.0 : (reduceMotion ? 1.0 : 1.08)
            let liftYOffset: CGFloat = isLanding ? 0 : -16

            itemCard(item: item, isLifted: !isLanding)
                .scaleEffect(liftedScale)
                .overlay(alignment: .top) {
                    if !isLanding {
                        dragTargetPill
                            .offset(y: -36)
                            .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }
                }
                .position(x: dragLocation.x, y: dragLocation.y + liftYOffset)
                .transition(.identity)
                .zIndex(999)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var dragTargetPill: some View {
        let targetRow = targetRowId.flatMap { id in rows.first(where: { $0.id == id }) }
        let dotColor: Color? = targetRow?.color ?? (targetRowId == TierBoardPolicy.pool ? .secondary : nil)
        let text: String = {
            guard let id = targetRowId else { return "Отмена" }
            if id == TierBoardPolicy.pool { return "В пул · \(targetIndex + 1)" }
            let label = targetRow?.label ?? ""
            return "\(label) · \(targetIndex + 1)"
        }()

        HStack(spacing: 5) {
            if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
            }
            Text(text)
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .glassForeground()
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .glassEffect(.regular, in: .capsule)
        .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
    }

    // MARK: - Логика перетаскивания

    private func hitTestItem(at windowPoint: CGPoint) -> (TierListItem, String)? {
        guard !isInteracting else { return nil }
        guard let hit = itemGeometries.first(where: { $0.frame.insetBy(dx: -3, dy: -3).contains(windowPoint) }) else {
            return nil
        }
        if hit.rowId == TierBoardPolicy.pool,
           let item = unranked.first(where: { $0.mediaId == hit.mediaId }) {
            return (item, TierBoardPolicy.pool)
        }
        if let row = rows.first(where: { $0.id == hit.rowId }),
           let item = row.items.first(where: { $0.mediaId == hit.mediaId }) {
            return (item, row.id)
        }
        return nil
    }

    private func startDragging(item: TierListItem, sourceRowId: String, windowPoint: CGPoint) {
        landingTask?.cancel()
        landingTask = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        if let frame = itemGeometries.first(where: { $0.mediaId == item.mediaId && $0.rowId == sourceRowId })?.frame {
            grabOffset = CGPoint(x: windowPoint.x - frame.midX, y: windowPoint.y - frame.midY)
        } else {
            grabOffset = .zero
        }

        let startIndex = currentIndex(for: item.mediaId, in: sourceRowId) ?? 0
        let localPoint = CGPoint(
            x: windowPoint.x - boardGlobalFrame.minX - grabOffset.x,
            y: windowPoint.y - boardGlobalFrame.minY - grabOffset.y
        )

        dragLocation = localPoint
        lastDragWindowPoint = windowPoint
        activeDraggedItem = item
        draggedFromRowId = sourceRowId
        draggedFromIndex = startIndex

        withAnimation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.78)) {
            targetRowId = sourceRowId
            targetIndex = startIndex
            isLanding = false
            isDragging = true
            isDraggingActive = true
        }
    }

    private func handleDragMoved(windowPoint: CGPoint) {
        guard isDragging, activeDraggedItem != nil else { return }

        lastDragWindowPoint = windowPoint
        let localPoint = CGPoint(
            x: windowPoint.x - boardGlobalFrame.minX - grabOffset.x,
            y: windowPoint.y - boardGlobalFrame.minY - grabOffset.y
        )
        dragLocation = localPoint

        // Точка прицеливания совпадает с приподнятым центром карточки
        let aimPoint = CGPoint(
            x: windowPoint.x - grabOffset.x,
            y: windowPoint.y - grabOffset.y - 12
        )

        guard let newTargetRowId = findTargetRow(at: aimPoint) else {
            if targetRowId != nil {
                withAnimation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.82)) {
                    targetRowId = nil
                }
            }
            return
        }

        let newTargetIndex = findTargetIndex(in: newTargetRowId, at: aimPoint)

        if newTargetRowId != targetRowId || newTargetIndex != targetIndex {
            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.80)) {
                targetRowId = newTargetRowId
                targetIndex = newTargetIndex
            }
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    // MARK: - Плавное приземление карточки точно в освободившийся слот

    private func commitMove() {
        guard isDragging, let dragged = activeDraggedItem else {
            cancelDrag()
            return
        }

        let finalRow = targetRowId ?? draggedFromRowId
        let finalIndex = targetRowId != nil ? targetIndex : draggedFromIndex

        guard let destinationRow = finalRow else {
            cancelDragImmediately()
            return
        }

        if targetRowId == nil {
            // Отпустили за пределами доски — возвращаем слот на исходное место перед приземлением
            withAnimation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.82)) {
                targetRowId = draggedFromRowId
                targetIndex = draggedFromIndex
            }
        }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        // Если Reduce Motion или слот вне экрана — фиксируем сразу
        if reduceMotion || placeholderGlobalFrame == .zero || targetRowId == nil {
            finishCommitImmediately(mediaId: dragged.mediaId, destinationRow: destinationRow, index: finalIndex)
            return
        }

        let targetLocalCenter = CGPoint(
            x: placeholderGlobalFrame.midX - boardGlobalFrame.minX,
            y: placeholderGlobalFrame.midY - boardGlobalFrame.minY
        )

        isDragging = false
        withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
            isLanding = true
            dragLocation = targetLocalCenter
        }

        landingTask?.cancel()
        landingTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 210_000_000)
            guard !Task.isCancelled else { return }
            finishCommitImmediately(mediaId: dragged.mediaId, destinationRow: destinationRow, index: finalIndex)
        }
    }

    private func finishCommitImmediately(mediaId: String, destinationRow: String, index: Int) {
        var tx = Transaction()
        tx.disablesAnimations = isLanding
        withTransaction(tx) {
            TierBoardPolicy.move(mediaId, to: destinationRow, at: index, rows: &rows, unranked: &unranked)
            activeDraggedItem = nil
            draggedFromRowId = nil
            targetRowId = nil
            placeholderGlobalFrame = .zero
            isDragging = false
            isLanding = false
            isDraggingActive = false
        }
    }

    private func cancelDrag() {
        guard isDragging, activeDraggedItem != nil else {
            cancelDragImmediately()
            return
        }
        if let originRow = draggedFromRowId {
            withAnimation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.82)) {
                targetRowId = originRow
                targetIndex = draggedFromIndex
            }
        }
        cancelDragImmediately()
    }

    private func cancelDragImmediately() {
        landingTask?.cancel()
        landingTask = nil
        guard isDragging || isLanding || activeDraggedItem != nil else { return }
        withAnimation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.84)) {
            activeDraggedItem = nil
            draggedFromRowId = nil
            targetRowId = nil
            placeholderGlobalFrame = .zero
            isDragging = false
            isLanding = false
            isDraggingActive = false
        }
    }

    // MARK: - Детерминированный hit-test по сетке (без дрожания от анимированных карточек)

    private func findTargetRow(at aimPoint: CGPoint) -> String? {
        guard !rowGeometries.isEmpty else { return targetRowId ?? rows.first?.id ?? TierBoardPolicy.pool }

        guard let top = rowGeometries.map({ $0.frame.minY }).min(),
              let bottom = rowGeometries.map({ $0.frame.maxY }).max(),
              aimPoint.y >= top - 44,
              aimPoint.y <= bottom + 44,
              aimPoint.x >= boardGlobalFrame.minX - 40,
              aimPoint.x <= boardGlobalFrame.maxX + 40 else {
            return nil
        }

        // Гистерезис 6pt для текущей активной строки исключает мелькание на стыке двух тиров
        if let currentId = targetRowId,
           let currentRow = rowGeometries.first(where: { $0.rowId == currentId }),
           aimPoint.y >= currentRow.frame.minY - 6,
           aimPoint.y <= currentRow.frame.maxY + 6 {
            return currentId
        }

        if let exact = rowGeometries.first(where: { aimPoint.y >= $0.frame.minY && aimPoint.y <= $0.frame.maxY }) {
            return exact.rowId
        }

        return rowGeometries.min(by: {
            abs($0.frame.midY - aimPoint.y) < abs($1.frame.midY - aimPoint.y)
        })?.rowId
    }

    private func findTargetIndex(in rowId: String, at aimPoint: CGPoint) -> Int {
        let sourceItems: [TierListItem] = {
            if rowId == TierBoardPolicy.pool { return unranked }
            return rows.first(where: { $0.id == rowId })?.items ?? []
        }()
        let otherCount = sourceItems.filter { $0.mediaId != activeDraggedItem?.mediaId }.count
        guard otherCount > 0 else { return 0 }

        guard let gridFrame = gridGeometries.first(where: { $0.rowId == rowId })?.frame,
              gridFrame.width > 1 else {
            return otherCount
        }

        let stepX = posterWidth + itemSpacing
        let stepY = posterHeight + itemSpacing
        let localX = aimPoint.x - gridFrame.minX
        let localY = aimPoint.y - gridFrame.minY

        let maxLine = otherCount / columnsCount
        let line = min(maxLine, max(0, Int(floor(localY / stepY))))
        let col = min(columnsCount, max(0, Int(floor(localX / stepX + 0.5))))
        let rawIndex = line * columnsCount + col
        return min(otherCount, max(0, rawIndex))
    }

    private func currentIndex(for mediaId: String, in rowId: String) -> Int? {
        if rowId == TierBoardPolicy.pool {
            return unranked.firstIndex(where: { $0.mediaId == mediaId })
        }
        return rows.first(where: { $0.id == rowId })?.items.firstIndex(where: { $0.mediaId == mediaId })
    }
}

// MARK: - Неленивая обёрточная раскладка с единой минимальной высотой строки

private struct TierFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6
    var minHeight: CGFloat = 98

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 300
        guard !subviews.isEmpty else {
            return CGSize(width: maxWidth, height: minHeight)
        }

        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if currentX + size.width > maxWidth + 0.5 && currentX > 0 {
                currentX = 0
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            currentX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }

        return CGSize(width: maxWidth, height: max(minHeight, currentY + rowHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }

        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if currentX + size.width > bounds.maxX + 0.5 && currentX > bounds.minX {
                currentX = bounds.minX
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                proposal: ProposedViewSize(size)
            )
            currentX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Плавный аппаратный автоскролл экрана на базе CADisplayLink

private final class TierListDisplayLinkProxy: NSObject {
    private weak var target: TierListAutoScroller?

    init(target: TierListAutoScroller) {
        self.target = target
        super.init()
    }

    @objc func handleTick(_ link: CADisplayLink) {
        target?.handleDisplayLink(link)
    }
}

final class TierListAutoScroller {
    private weak var scrollView: UIScrollView?
    private var displayLink: CADisplayLink?
    private var proxy: TierListDisplayLinkProxy?
    private var touchPointInWindow: CGPoint = .zero
    private weak var window: UIWindow?
    private var onTick: (() -> Void)?

    func start(scrollView: UIScrollView, onTick: @escaping () -> Void) {
        stop()
        self.scrollView = scrollView
        self.onTick = onTick

        let proxy = TierListDisplayLinkProxy(target: self)
        self.proxy = proxy
        let link = CADisplayLink(target: proxy, selector: #selector(TierListDisplayLinkProxy.handleTick(_:)))
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    func updateTouch(pointInWindow: CGPoint, window: UIWindow?) {
        self.touchPointInWindow = pointInWindow
        if self.window == nil {
            self.window = window
        }
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        proxy = nil
        scrollView = nil
        window = nil
        onTick = nil
        touchPointInWindow = .zero
    }

    func handleDisplayLink(_ link: CADisplayLink) {
        guard let scrollView = scrollView, touchPointInWindow != .zero else { return }
        guard let window = window ?? scrollView.window else { return }

        let visible = scrollView.convert(scrollView.bounds, to: window).intersection(window.bounds)
        let safeTop = max(window.safeAreaInsets.top, visible.minY)
        let safeBottom = max(window.safeAreaInsets.bottom, window.bounds.maxY - visible.maxY)
        let windowBounds = window.bounds

        let topBarThreshold: CGFloat = max(safeTop + 44.0, 90.0)
        let topAutoScrollZone: CGFloat = topBarThreshold + 105.0

        let bottomBarThreshold: CGFloat = max(windowBounds.height - safeBottom - 20.0, 200.0)
        let bottomAutoScrollZone: CGFloat = bottomBarThreshold - 105.0

        let touchY = touchPointInWindow.y
        var velocity: CGFloat = 0.0

        if touchY < topAutoScrollZone {
            let distance: CGFloat = topAutoScrollZone - touchY
            let progress: CGFloat = min(1.0, max(0.0, distance / 105.0))
            velocity = -(140.0 + 500.0 * progress)
        } else if touchY > bottomAutoScrollZone {
            let distance: CGFloat = touchY - bottomAutoScrollZone
            let progress: CGFloat = min(1.0, max(0.0, distance / 105.0))
            velocity = (140.0 + 500.0 * progress)
        }

        guard velocity != 0.0 else { return }

        let rawDt: Double = link.targetTimestamp - link.timestamp
        let clampedDt: Double = min(max(rawDt, 1.0 / 120.0), 1.0 / 30.0)
        let step: CGFloat = velocity * CGFloat(clampedDt)

        let minOffset: CGFloat = -scrollView.adjustedContentInset.top
        let maxOffset: CGFloat = max(minOffset, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)

        let currentOffset: CGFloat = scrollView.contentOffset.y
        let newOffset: CGFloat = min(max(currentOffset + step, minOffset), maxOffset)

        if abs(newOffset - currentOffset) > 0.1 {
            scrollView.contentOffset.y = newOffset
            onTick?()
        }
    }
}

// MARK: - Единый UIKit-распознаватель перетаскивания на уровне ScrollView доски

/// Вешает ровно один UILongPressGestureRecognizer на родительский UIScrollView,
/// благодаря чему живое удаление/вставка слотов в ForEach никогда не обрывает перетаскивание,
/// а обычные тапы и вертикальный скролл работают без единого миллисекундного лага.
private struct BoardDragGestureHost: UIViewRepresentable {
    var onHitTestItem: (CGPoint) -> (TierListItem, String)?
    var onLift: (TierListItem, String, CGPoint) -> Void
    var onMove: (CGPoint) -> Void
    var onDrop: () -> Void
    var onCancel: () -> Void

    func makeUIView(context: Context) -> BoardDragAnchorView {
        let view = BoardDragAnchorView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onAttachToWindow = { [weak coordinator = context.coordinator] anchor in
            coordinator?.attachIfNeeded(from: anchor)
        }
        return view
    }

    func updateUIView(_ uiView: BoardDragAnchorView, context: Context) {
        context.coordinator.onHitTestItem = onHitTestItem
        context.coordinator.onLift = onLift
        context.coordinator.onMove = onMove
        context.coordinator.onDrop = onDrop
        context.coordinator.onCancel = onCancel
        context.coordinator.attachIfNeeded(from: uiView)
    }

    static func dismantleUIView(_ uiView: BoardDragAnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onHitTestItem: onHitTestItem,
            onLift: onLift,
            onMove: onMove,
            onDrop: onDrop,
            onCancel: onCancel
        )
    }

    final class BoardDragAnchorView: UIView {
        var onAttachToWindow: ((UIView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                onAttachToWindow?(self)
            }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onHitTestItem: (CGPoint) -> (TierListItem, String)?
        var onLift: (TierListItem, String, CGPoint) -> Void
        var onMove: (CGPoint) -> Void
        var onDrop: () -> Void
        var onCancel: () -> Void

        private weak var attachedScrollView: UIScrollView?
        private weak var cachedWindow: UIWindow?
        private var recognizer: UILongPressGestureRecognizer?
        private var pendingHit: (TierListItem, String)?
        private(set) var isDraggingActive = false
        private let autoScroller = TierListAutoScroller()
        private var lastWindowPoint: CGPoint = .zero
        private var inactiveObserver: NSObjectProtocol?

        init(
            onHitTestItem: @escaping (CGPoint) -> (TierListItem, String)?,
            onLift: @escaping (TierListItem, String, CGPoint) -> Void,
            onMove: @escaping (CGPoint) -> Void,
            onDrop: @escaping () -> Void,
            onCancel: @escaping () -> Void
        ) {
            self.onHitTestItem = onHitTestItem
            self.onLift = onLift
            self.onMove = onMove
            self.onDrop = onDrop
            self.onCancel = onCancel
            super.init()
            inactiveObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.cancelInteraction()
            }
        }

        deinit {
            if let inactiveObserver { NotificationCenter.default.removeObserver(inactiveObserver) }
            autoScroller.stop()
            let scroll = attachedScrollView
            let rec = recognizer
            let wasDragging = isDraggingActive
            let cancelBlock = onCancel
            DispatchQueue.main.async {
                if let rec { scroll?.removeGestureRecognizer(rec) }
                scroll?.panGestureRecognizer.isEnabled = true
                if wasDragging { cancelBlock() }
            }
        }

        func attachIfNeeded(from anchor: UIView) {
            guard let scrollView = anchor.findParentScrollView() else { return }
            if attachedScrollView === scrollView, recognizer != nil { return }
            detach()

            let rec = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            rec.minimumPressDuration = 0.18
            rec.allowableMovement = 10
            rec.cancelsTouchesInView = true
            rec.delegate = self
            scrollView.addGestureRecognizer(rec)

            self.attachedScrollView = scrollView
            self.recognizer = rec
        }

        func detach() {
            cancelInteraction()
            if let rec = recognizer, let scroll = attachedScrollView {
                scroll.removeGestureRecognizer(rec)
            }
            recognizer = nil
            attachedScrollView = nil
        }

        func cancelInteraction() {
            autoScroller.stop()
            attachedScrollView?.panGestureRecognizer.isEnabled = true
            pendingHit = nil
            guard isDraggingActive else { return }
            isDraggingActive = false
            let cancel = onCancel
            DispatchQueue.main.async { cancel() }
        }

        private func finishDrag(cancelled: Bool) {
            guard isDraggingActive else { return }
            isDraggingActive = false
            pendingHit = nil
            autoScroller.stop()
            attachedScrollView?.panGestureRecognizer.isEnabled = true
            if cancelled {
                onCancel()
            } else {
                onDrop()
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let window = attachedScrollView?.window ?? activeKeyWindow() else { return false }
            let windowPoint = gestureRecognizer.location(in: window)
            if let hit = onHitTestItem(windowPoint) {
                pendingHit = hit
                return true
            }
            pendingHit = nil
            return false
        }

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            let activeWindow = attachedScrollView?.window ?? cachedWindow ?? activeKeyWindow()

            switch gesture.state {
            case .began:
                guard let window = activeWindow else { return }
                let windowPoint = gesture.location(in: window)
                guard let (item, sourceRowId) = pendingHit ?? onHitTestItem(windowPoint) else { return }

                isDraggingActive = true
                cachedWindow = window
                attachedScrollView?.panGestureRecognizer.isEnabled = false
                lastWindowPoint = windowPoint

                if let scrollView = attachedScrollView {
                    autoScroller.start(scrollView: scrollView) { [weak self] in
                        self?.handleAutoScrollTick()
                    }
                    autoScroller.updateTouch(pointInWindow: windowPoint, window: window)
                }

                onLift(item, sourceRowId, windowPoint)

            case .changed:
                guard isDraggingActive, let window = activeWindow else { return }
                let windowPoint = gesture.location(in: window)
                lastWindowPoint = windowPoint
                autoScroller.updateTouch(pointInWindow: windowPoint, window: window)
                onMove(windowPoint)

            case .ended:
                finishDrag(cancelled: false)

            case .cancelled, .failed:
                finishDrag(cancelled: true)

            default:
                break
            }
        }

        private func handleAutoScrollTick() {
            guard isDraggingActive else { return }
            onMove(lastWindowPoint)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if gestureRecognizer.state == .began || gestureRecognizer.state == .changed {
                return false
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        private func activeKeyWindow() -> UIWindow? {
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first(where: { $0.isKeyWindow })
        }
    }
}

private extension UIView {
    func findParentScrollView() -> UIScrollView? {
        var current = self.superview
        while let view = current {
            if let scrollView = view as? UIScrollView {
                return scrollView
            }
            current = view.superview
        }
        return nil
    }
}

// MARK: - Системная палитра уровней (Apple Dark Palette)

enum TierRowPalette {
    static let colors: [(name: String, hex: String)] = [
        ("Красный", "FF453A"), ("Оранжевый", "FF9F0A"), ("Жёлтый", "FFD60A"),
        ("Зелёный", "30D158"), ("Мятный", "66D4CF"), ("Бирюзовый", "64D2FF"),
        ("Голубой", "0A84FF"), ("Синий", "5E5CE6"), ("Фиолетовый", "BF5AF2"),
        ("Розовый", "FF375F"), ("Коричневый", "AC8E68"), ("Серый", "8E8E93")
    ]
}
