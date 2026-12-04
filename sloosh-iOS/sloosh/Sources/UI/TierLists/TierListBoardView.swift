import SwiftUI
import UIKit

// MARK: - Геометрия строк и сеток доски в глобальных координатах окна

struct BoardRowGeometry: Equatable {
    let rowId: String
    let frame: CGRect
}

struct BoardGridGeometry: Equatable {
    let rowId: String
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

private struct PoolHeaderHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 30
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 1 { value = next }
    }
}

// MARK: - Изолированное 120fps-состояние поднятой карточки (без перерисовки всей доски)

@MainActor
private final class TierBoardDragOverlayModel: ObservableObject {
    @Published var item: TierListItem?
    @Published var position: CGPoint = .zero
    @Published var liftYOffset: CGFloat = 0
    @Published var scale: CGFloat = 1.0
    @Published var tiltDegrees: Double = 0
    @Published var shadowStrength: Double = 0
    @Published var isVisible: Bool = false
    @Published var isLanding: Bool = false
    @Published var posterWidth: CGFloat = 68
    @Published var posterHeight: CGFloat = 100

    private var lastWindowX: CGFloat?
    private var smoothedDx: CGFloat = 0
    private var tiltResetTask: Task<Void, Never>?

    nonisolated init() {}

    func beginLift(item: TierListItem, at localCenter: CGPoint, width: CGFloat, height: CGFloat) {
        tiltResetTask?.cancel()
        tiltResetTask = nil
        lastWindowX = nil
        smoothedDx = 0
        self.item = item
        self.posterWidth = width
        self.posterHeight = height
        self.position = localCenter
        self.liftYOffset = 0
        self.scale = 1.0
        self.tiltDegrees = 0
        self.shadowStrength = 0
        self.isLanding = false
        self.isVisible = true
    }

    func updatePosition(_ localCenter: CGPoint, windowX: CGFloat, reduceMotion: Bool) {
        self.position = localCenter
        guard !reduceMotion else {
            self.tiltDegrees = 0
            return
        }
        if let prevX = lastWindowX {
            let rawDx = max(-18, min(18, windowX - prevX))
            smoothedDx = smoothedDx * 0.62 + rawDx * 0.38
            self.tiltDegrees = max(-3.5, min(3.5, Double(smoothedDx) * 0.28))
        }
        lastWindowX = windowX

        tiltResetTask?.cancel()
        tiltResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 85_000_000)
            guard !Task.isCancelled, let self, self.isVisible, !self.isLanding else { return }
            self.smoothedDx = 0
            withAnimation(.spring(duration: 0.24, bounce: 0.10)) {
                self.tiltDegrees = 0
            }
        }
    }

    func cancelTiltDecay() {
        tiltResetTask?.cancel()
        tiltResetTask = nil
        lastWindowX = nil
        smoothedDx = 0
    }

    func reset() {
        cancelTiltDecay()
        item = nil
        isVisible = false
        isLanding = false
        liftYOffset = 0
        scale = 1.0
        tiltDegrees = 0
        shadowStrength = 0
    }
}

// MARK: - Единая плитка постера (одинакова в сетке и в полёте — бесшовная стыковка)

private struct TierPosterTileView: View {
    let item: TierListItem
    let width: CGFloat
    let height: CGFloat
    var shadowStrength: Double = 0

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)

        Color(UIColor.tertiarySystemFill)
            .frame(width: width, height: height)
            .overlay {
                AsyncCachedImage(
                    url: item.resolvedPosterURL.flatMap { URL(string: $0) },
                    placeholder: { Color.clear },
                    content: { image in
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    },
                    fallback: {
                        ZStack {
                            Color(UIColor.tertiarySystemFill)
                            Text(item.title)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .lineLimit(3)
                                .padding(4)
                        }
                    }
                )
            }
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(Color.white.opacity(0.09), lineWidth: 0.5)
            )
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.32),
                            Color.white.opacity(0.06)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
                .opacity(shadowStrength)
            )
            .shadow(
                color: Color.black.opacity(0.12 + 0.30 * shadowStrength),
                radius: 2 + 18 * shadowStrength,
                x: 0,
                y: 1 + 12 * shadowStrength
            )
    }
}

private struct DraggedCardOverlayView: View {
    @ObservedObject var model: TierBoardDragOverlayModel

    var body: some View {
        if model.isVisible, let item = model.item {
            TierPosterTileView(
                item: item,
                width: model.posterWidth,
                height: model.posterHeight,
                shadowStrength: model.shadowStrength
            )
            .scaleEffect(model.scale)
            .rotationEffect(.degrees(model.tiltDegrees))
            .offset(
                x: model.position.x - model.posterWidth * 0.5,
                y: model.position.y - model.posterHeight * 0.5 + model.liftYOffset
            )
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Единый чип уровня в стиле Apple Tinted Liquid Glass

/// Минималистичная стеклянная плитка уровня с деликатным цветным тинтом и контрастной буквой цвета уровня.
/// Выглядит одинаково ярко и контрастно как в редакторе, так и при просмотре опубликованного тир-листа.
struct TierChipBadge: View {
    let label: String
    let colorHex: String
    var fontSize: CGFloat = 19
    var cornerRadius: CGFloat = 11
    var horizontalPadding: CGFloat = 4
    var isEmphasized: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    static func accentColor(hex: String, scheme: ColorScheme) -> Color {
        let resolvedHex = TierRowPalette.displayHex(for: hex)
        guard let base = UIColor(hex: resolvedHex) else { return .secondary }
        if scheme == .dark {
            return Color(base)
        }
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if base.getHue(&h, saturation: &s, brightness: &b, alpha: &a) {
            let adjustedBrightness = min(b, 0.62)
            let adjustedSaturation = min(1.0, s * 1.15)
            return Color(UIColor(hue: h, saturation: adjustedSaturation, brightness: adjustedBrightness, alpha: a))
        }
        return Color(base)
    }

    var body: some View {
        let accent = Self.accentColor(hex: colorHex, scheme: colorScheme)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let tintOpacity: Double = colorScheme == .dark
            ? (isEmphasized ? 0.30 : 0.22)
            : (isEmphasized ? 0.22 : 0.15)
        let borderOpacity: Double = colorScheme == .dark
            ? (isEmphasized ? 0.56 : 0.38)
            : (isEmphasized ? 0.44 : 0.30)

        ZStack {
            shape
                .fill(accent.opacity(tintOpacity))
                .glassEffect(.regular, in: shape)

            shape
                .strokeBorder(accent.opacity(borderOpacity), lineWidth: 0.75)

            Text(label)
                .font(.system(size: fontSize, weight: .bold))
                .foregroundStyle(accent)
                .minimumScaleFactor(0.38)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, horizontalPadding)
        }
    }
}

/// Минималистичная доска тир-листа в стиле Apple:
/// - Детерминированная 4-колоночная сетка на явных координатах (.offset): все соседние карточки
///   плавно расступаются по X и Y (включая переносы строк) на аппаратных 120fps пружинах.
/// - Изолированный оверлей поднятой карточки: движение пальца не перерисовывает доску.
/// - Точная симметричная математика границ влево/вправо/вверх/вниз и точное математическое
///   приземление прямо в целевой слот без замираний и телепортаций.
/// - Деликатная глубина резкости (optical rack focus): неактивные уровни мягко отступают на фон
///   с лёгким размытием, выделяя целевой уровень в кристальном фокусе.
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

    // MARK: - Состояние геометрии и взаимодействия

    @State private var overlayModel = TierBoardDragOverlayModel()
    @State private var rowGeometries: [BoardRowGeometry] = []
    @State private var gridGeometries: [BoardGridGeometry] = []
    @State private var boardGlobalFrame: CGRect = .zero
    @State private var boardWidth: CGFloat = UIScreen.main.bounds.width
    @State private var poolHeaderHeight: CGFloat = 30

    @State private var activeDraggedItem: TierListItem?
    @State private var draggedFromRowId: String?
    @State private var draggedFromIndex: Int = 0
    @State private var targetRowId: String?
    @State private var targetIndex: Int = 0
    @State private var lastDragWindowPoint: CGPoint = .zero
    @State private var grabOffset: CGPoint = .zero
    @State private var isDragging = false
    @State private var isLanding = false
    @State private var dragSessionId: Int = 0
    @State private var landingGeneration: Int = 0
    @State private var landingWatchdogTask: Task<Void, Never>?
    @State private var pendingLanding: (mediaId: String, destinationRow: String, index: Int)?

    // MARK: - Адаптивные пропорции доски (единые 16pt поля и ровные 4 колонки)

    private let outerHorizontalPadding: CGFloat = 16
    private let rowInnerPadding: CGFloat = 8
    private let rowSpacing: CGFloat = 10
    private let poolTopPadding: CGFloat = 6
    private let poolHeaderSpacing: CGFloat = 10
    private let chipWidth: CGFloat = 48
    private let chipToGridSpacing: CGFloat = 10
    private let itemSpacing: CGFloat = 6
    private let columnsCount: Int = 4

    private var gridLeadingX: CGFloat {
        outerHorizontalPadding + rowInnerPadding + chipWidth + chipToGridSpacing
    }

    private var posterWidth: CGFloat {
        let rowContentWidth = max(240, boardWidth - outerHorizontalPadding * 2 - rowInnerPadding * 2)
        let gridWidth = max(180, rowContentWidth - chipWidth - chipToGridSpacing)
        let raw = (gridWidth - itemSpacing * CGFloat(columnsCount - 1)) / CGFloat(columnsCount)
        let halfPointFloored = floor(raw * 2) / 2
        return min(84, max(54, halfPointFloored))
    }

    private var posterHeight: CGFloat {
        round(posterWidth * 1.48)
    }

    private var isInteracting: Bool {
        activeDraggedItem != nil || isDragging || isLanding
    }

    var body: some View {
        boardStack
            .onPreferenceChange(BoardRowGeometryKey.self) { rowGeometries = $0 }
            .onPreferenceChange(BoardGridGeometryKey.self) { gridGeometries = $0 }
            .onPreferenceChange(PoolHeaderHeightKey.self) { poolHeaderHeight = $0 }
            .overlay(alignment: .topLeading) {
                DraggedCardOverlayView(model: overlayModel)
                    .zIndex(999)
            }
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
                            if activeDraggedItem != nil && !isLanding && lastDragWindowPoint != .zero {
                                let localPoint = CGPoint(
                                    x: lastDragWindowPoint.x - newFrame.minX - grabOffset.x,
                                    y: lastDragWindowPoint.y - newFrame.minY - grabOffset.y
                                )
                                overlayModel.position = localPoint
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
                        onLift: { item, sourceRowId, cardFrame, windowPoint, liveBoardOrigin in
                            startDragging(
                                item: item,
                                sourceRowId: sourceRowId,
                                cardFrame: cardFrame,
                                windowPoint: windowPoint,
                                liveBoardOrigin: liveBoardOrigin
                            )
                        },
                        onMove: { windowPoint, liveBoardOrigin in
                            handleDragMoved(windowPoint: windowPoint, liveBoardOrigin: liveBoardOrigin)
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
        VStack(alignment: .leading, spacing: rowSpacing) {
            ForEach(rows) { row in
                tierRow(row)
            }
            if mode == .edit || !unranked.isEmpty {
                poolRow
                    .padding(.top, poolTopPadding)
            }
        }
        .padding(.horizontal, outerHorizontalPadding)
    }

    // MARK: - Строка уровня с деликатным фокусом глубины резкости

    @ViewBuilder
    private func tierRow(_ row: TierRow) -> some View {
        let isTargeted = isDragging && targetRowId == row.id
        let isReceded = isDragging && targetRowId != nil && targetRowId != row.id
        let otherItems = displayedOtherItems(for: row.id, sourceItems: row.items)
        let placeholderIdx = placeholderIndex(for: row.id, otherCount: otherItems.count)
        let totalSlots = otherItems.count + (placeholderIdx != nil ? 1 : 0)
        let rowGridHeight = gridHeight(forSlotCount: totalSlots)

        HStack(alignment: .top, spacing: chipToGridSpacing) {
            chip(row: row, isTargeted: isTargeted, height: rowGridHeight)
            itemsGrid(
                rowId: row.id,
                otherItems: otherItems,
                placeholderIndex: placeholderIdx,
                gridHeight: rowGridHeight
            )
        }
        .padding(rowInnerPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(isTargeted ? Color.primary.opacity(0.03) : .clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isTargeted ? Color.primary.opacity(0.18) : Color(UIColor.separator).opacity(0.24),
                    lineWidth: isTargeted ? 0.75 : 0.5
                )
        )
        .opacity(isReceded ? 0.54 : 1.0)
        .blur(radius: isReceded && !reduceMotion ? 1.3 : 0)
        .scaleEffect(isReceded && !reduceMotion ? 0.986 : 1.0)
        .animation(
            reduceMotion ? .easeOut(duration: 0.16) : .spring(duration: 0.30, bounce: 0.08),
            value: isReceded
        )
        .animation(.easeOut(duration: 0.18), value: isTargeted)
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

    // MARK: - Чип уровня (без .disabled в режиме просмотра — одинаковая яркость и контраст)

    @ViewBuilder
    private func chip(row: TierRow, isTargeted: Bool, height: CGFloat) -> some View {
        let badge = TierChipBadge(
            label: row.label,
            colorHex: row.colorHex,
            fontSize: 19,
            cornerRadius: 11,
            isEmphasized: isTargeted
        )
        .frame(width: chipWidth, height: height)
        .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.14), value: height)

        if mode == .edit {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onTapRow?(row)
            } label: {
                badge
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Уровень \(row.label)")
            .accessibilityHint("Настроить название, цвет и порядок")
        } else {
            badge
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Уровень \(row.label)")
        }
    }

    // MARK: - Детерминированная 4-колоночная сетка с аппаратной 120fps анимацией сдвига карточек

    private func displayedOtherItems(for rowId: String, sourceItems: [TierListItem]) -> [TierListItem] {
        guard isInteracting, let dragged = activeDraggedItem else {
            return sourceItems
        }
        return sourceItems.filter { $0.mediaId != dragged.mediaId }
    }

    private func placeholderIndex(for rowId: String, otherCount: Int) -> Int? {
        guard isInteracting, activeDraggedItem != nil, targetRowId == rowId else {
            return nil
        }
        return min(max(0, targetIndex), otherCount)
    }

    private func gridHeight(forSlotCount slotCount: Int) -> CGFloat {
        let lines = max(1, (slotCount + columnsCount - 1) / columnsCount)
        return CGFloat(lines) * posterHeight + CGFloat(lines - 1) * itemSpacing
    }

    @ViewBuilder
    private func itemsGrid(
        rowId: String,
        otherItems: [TierListItem],
        placeholderIndex: Int?,
        gridHeight: CGFloat
    ) -> some View {
        let stepX = posterWidth + itemSpacing
        let stepY = posterHeight + itemSpacing
        let slotSpring: Animation? = reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.16)

        ZStack(alignment: .topLeading) {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: gridHeight)
                .contentShape(Rectangle())

            if let pIdx = placeholderIndex {
                let px = CGFloat(pIdx % columnsCount) * stepX
                let py = CGFloat(pIdx / columnsCount) * stepY
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.primary.opacity(0.065))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                    )
                    .frame(width: posterWidth, height: posterHeight)
                    .scaleEffect(isDragging ? 1.0 : 0.94)
                    .opacity(isDragging ? 1.0 : 0.0)
                    .offset(x: px, y: py)
                    .animation(slotSpring, value: pIdx)
                    .animation(.easeOut(duration: 0.20), value: isDragging)
                    .allowsHitTesting(false)
            }

            ForEach(Array(otherItems.enumerated()), id: \.element.mediaId) { index, item in
                let visualIndex = (placeholderIndex != nil && index >= placeholderIndex!) ? index + 1 : index
                let x = CGFloat(visualIndex % columnsCount) * stepX
                let y = CGFloat(visualIndex / columnsCount) * stepY

                itemCell(item: item)
                    .offset(x: x, y: y)
                    .animation(slotSpring, value: visualIndex)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .frame(maxWidth: .infinity, minHeight: gridHeight, maxHeight: gridHeight, alignment: .topLeading)
        .animation(slotSpring, value: gridHeight)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: BoardGridGeometryKey.self,
                    value: [BoardGridGeometry(rowId: rowId, frame: geo.frame(in: .global))]
                )
            }
        )
    }

    // MARK: - Ячейка постера

    @ViewBuilder
    private func itemCell(item: TierListItem) -> some View {
        TierPosterTileView(
            item: item,
            width: posterWidth,
            height: posterHeight,
            shadowStrength: 0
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

    // MARK: - Пул «Не распределено»

    private var poolRow: some View {
        let isTargeted = isDragging && targetRowId == TierBoardPolicy.pool
        let isReceded = isDragging && targetRowId != nil && targetRowId != TierBoardPolicy.pool
        let otherItems = displayedOtherItems(for: TierBoardPolicy.pool, sourceItems: unranked)
        let placeholderIdx = placeholderIndex(for: TierBoardPolicy.pool, otherCount: otherItems.count)
        let totalSlots = otherItems.count + (placeholderIdx != nil ? 1 : 0)
        let poolGridHeight = gridHeight(forSlotCount: totalSlots)

        return VStack(alignment: .leading, spacing: poolHeaderSpacing) {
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
            .frame(minHeight: 30)
            .padding(.horizontal, 2)
            .background(
                GeometryReader { geo in
                    Color.clear.preference(key: PoolHeaderHeightKey.self, value: geo.size.height)
                }
            )

            if totalSlots == 0 && mode == .edit {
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
                                isTargeted ? Color.primary.opacity(0.18) : Color(UIColor.separator).opacity(0.24),
                                lineWidth: isTargeted ? 0.75 : 0.5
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
                    TierChipBadge(
                        label: "?",
                        colorHex: "8E8E93",
                        fontSize: 19,
                        cornerRadius: 11,
                        isEmphasized: isTargeted
                    )
                    .frame(width: chipWidth, height: poolGridHeight)
                    .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.14), value: poolGridHeight)

                    itemsGrid(
                        rowId: TierBoardPolicy.pool,
                        otherItems: otherItems,
                        placeholderIndex: placeholderIdx,
                        gridHeight: poolGridHeight
                    )
                }
                .padding(rowInnerPadding)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(UIColor.secondarySystemGroupedBackground).opacity(0.75))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(isTargeted ? Color.primary.opacity(0.03) : .clear)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            isTargeted ? Color.primary.opacity(0.18) : Color(UIColor.separator).opacity(0.24),
                            lineWidth: isTargeted ? 0.75 : 0.5
                        )
                )
                .id(TierBoardPolicy.pool)
            }
        }
        .opacity(isReceded ? 0.54 : 1.0)
        .blur(radius: isReceded && !reduceMotion ? 1.3 : 0)
        .scaleEffect(isReceded && !reduceMotion ? 0.986 : 1.0)
        .animation(
            reduceMotion ? .easeOut(duration: 0.16) : .spring(duration: 0.30, bounce: 0.08),
            value: isReceded
        )
        .animation(.easeOut(duration: 0.18), value: isTargeted)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: BoardRowGeometryKey.self,
                    value: [BoardRowGeometry(rowId: TierBoardPolicy.pool, frame: geo.frame(in: .global))]
                )
            }
        )
    }

    // MARK: - Математический hit-test по сетке (без 60 PreferenceKey на карточках)

    private func hitTestItem(at windowPoint: CGPoint) -> (TierListItem, String, CGRect)? {
        if isLanding {
            flushPendingLandingIfNeeded()
        }
        guard activeDraggedItem == nil else { return nil }

        let stepX = posterWidth + itemSpacing
        let stepY = posterHeight + itemSpacing

        for grid in gridGeometries {
            guard grid.frame.insetBy(dx: -4, dy: -4).contains(windowPoint) else { continue }
            let items: [TierListItem] = {
                if grid.rowId == TierBoardPolicy.pool { return unranked }
                return rows.first(where: { $0.id == grid.rowId })?.items ?? []
            }()
            guard !items.isEmpty else { continue }

            let localX = windowPoint.x - grid.frame.minX
            let localY = windowPoint.y - grid.frame.minY
            let col = Int(floor((localX + itemSpacing * 0.5) / stepX))
            let line = Int(floor((localY + itemSpacing * 0.5) / stepY))
            guard col >= 0, col < columnsCount, line >= 0 else { continue }
            let index = line * columnsCount + col
            guard items.indices.contains(index) else { continue }

            let cardFrame = CGRect(
                x: grid.frame.minX + CGFloat(col) * stepX,
                y: grid.frame.minY + CGFloat(line) * stepY,
                width: posterWidth,
                height: posterHeight
            )
            if cardFrame.insetBy(dx: -4, dy: -4).contains(windowPoint) {
                return (items[index], grid.rowId, cardFrame)
            }
        }
        return nil
    }

    // MARK: - Подъём, ведение и бесшовное приземление карточки

    private func startDragging(
        item: TierListItem,
        sourceRowId: String,
        cardFrame: CGRect,
        windowPoint: CGPoint,
        liveBoardOrigin: CGPoint?
    ) {
        flushPendingLandingIfNeeded()

        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        let boardOrigin = liveBoardOrigin ?? boardGlobalFrame.origin
        grabOffset = CGPoint(x: windowPoint.x - cardFrame.midX, y: windowPoint.y - cardFrame.midY)

        let startIndex = currentIndex(for: item.mediaId, in: sourceRowId) ?? 0
        let cardLocalCenter = CGPoint(
            x: cardFrame.midX - boardOrigin.x,
            y: cardFrame.midY - boardOrigin.y
        )

        lastDragWindowPoint = windowPoint
        dragSessionId += 1
        let session = dragSessionId

        // Шаг 1 (кадр 0): атомарная подмена без анимации — реальная карточка скрывается,
        // а оверлей появляется ровно в том же пикселе и масштабе 1.0 (ноль скачка)
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            activeDraggedItem = item
            draggedFromRowId = sourceRowId
            draggedFromIndex = startIndex
            targetRowId = sourceRowId
            targetIndex = startIndex
            isDragging = false
            isLanding = false
            isDraggingActive = true
            overlayModel.beginLift(
                item: item,
                at: cardLocalCenter,
                width: posterWidth,
                height: posterHeight
            )
        }

        // Шаг 2 (следующий тик после коммита кадра 0): настоящий упругий подъём 1.0 → 1.08,
        // плавное появление кармана и мягкое размытие неактивных уровней
        DispatchQueue.main.async {
            guard dragSessionId == session, activeDraggedItem?.mediaId == item.mediaId, !isLanding else { return }
            withAnimation(reduceMotion ? .easeOut(duration: 0.16) : .spring(duration: 0.28, bounce: 0.24)) {
                isDragging = true
                overlayModel.scale = reduceMotion ? 1.02 : 1.08
                overlayModel.liftYOffset = reduceMotion ? -4 : -12
                overlayModel.shadowStrength = 1.0
            }
        }
    }

    private func handleDragMoved(windowPoint: CGPoint, liveBoardOrigin: CGPoint?) {
        guard activeDraggedItem != nil, !isLanding else { return }

        lastDragWindowPoint = windowPoint
        let boardOrigin = liveBoardOrigin ?? boardGlobalFrame.origin
        let localPoint = CGPoint(
            x: windowPoint.x - boardOrigin.x - grabOffset.x,
            y: windowPoint.y - boardOrigin.y - grabOffset.y
        )
        overlayModel.updatePosition(localPoint, windowX: windowPoint.x, reduceMotion: reduceMotion)

        // Точный визуальный центр поднятой карточки в координатах окна
        let aimPoint = CGPoint(
            x: windowPoint.x - grabOffset.x,
            y: windowPoint.y - grabOffset.y + overlayModel.liftYOffset
        )

        guard let newTargetRowId = findTargetRow(at: aimPoint) else { return }
        let newTargetIndex = findTargetIndex(in: newTargetRowId, at: aimPoint)

        if newTargetRowId != targetRowId || newTargetIndex != targetIndex {
            withAnimation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.16)) {
                targetRowId = newTargetRowId
                targetIndex = newTargetIndex
            }
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    private func commitMove() {
        guard !isLanding, let dragged = activeDraggedItem else {
            cancelDragImmediately()
            return
        }

        dragSessionId += 1
        let destinationRow = targetRowId ?? draggedFromRowId ?? TierBoardPolicy.pool
        let finalIndex = targetRowId != nil ? targetIndex : draggedFromIndex

        overlayModel.cancelTiltDecay()

        if reduceMotion {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.75)
            finalizeCommit(mediaId: dragged.mediaId, destinationRow: destinationRow, index: finalIndex)
            return
        }

        let targetLocalCenter = slotLocalCenter(rowId: destinationRow, index: finalIndex)

        landingGeneration += 1
        let generation = landingGeneration
        pendingLanding = (mediaId: dragged.mediaId, destinationRow: destinationRow, index: finalIndex)

        withAnimation(.spring(duration: 0.30, bounce: 0.16), completionCriteria: .logicallyComplete) {
            targetRowId = destinationRow
            targetIndex = finalIndex
            isDragging = false
            isLanding = true
            overlayModel.isLanding = true
            overlayModel.position = targetLocalCenter
            overlayModel.liftYOffset = 0
            overlayModel.scale = 1.0
            overlayModel.tiltDegrees = 0
            overlayModel.shadowStrength = 0
        } completion: {
            guard landingGeneration == generation else { return }
            landingWatchdogTask?.cancel()
            landingWatchdogTask = nil
            pendingLanding = nil
            UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.72)
            finalizeCommit(mediaId: dragged.mediaId, destinationRow: destinationRow, index: finalIndex)
        }

        // Защитный таймер на случай прерывания анимации системой
        landingWatchdogTask?.cancel()
        landingWatchdogTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled, landingGeneration == generation, let pending = pendingLanding else { return }
            pendingLanding = nil
            finalizeCommit(mediaId: pending.mediaId, destinationRow: pending.destinationRow, index: pending.index)
        }
    }

    private func flushPendingLandingIfNeeded() {
        landingWatchdogTask?.cancel()
        landingWatchdogTask = nil
        guard let pending = pendingLanding else { return }
        landingGeneration += 1
        pendingLanding = nil
        finalizeCommit(mediaId: pending.mediaId, destinationRow: pending.destinationRow, index: pending.index)
    }

    private func finalizeCommit(mediaId: String, destinationRow: String, index: Int) {
        dragSessionId += 1
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            TierBoardPolicy.move(mediaId, to: destinationRow, at: index, rows: &rows, unranked: &unranked)
            activeDraggedItem = nil
            draggedFromRowId = nil
            targetRowId = nil
            isDragging = false
            isLanding = false
            isDraggingActive = false
            overlayModel.reset()
        }
    }

    private func cancelDrag() {
        guard !isLanding, let dragged = activeDraggedItem else {
            cancelDragImmediately()
            return
        }
        dragSessionId += 1
        let originRow = draggedFromRowId ?? targetRowId ?? TierBoardPolicy.pool
        let originIndex = draggedFromIndex

        overlayModel.cancelTiltDecay()

        if reduceMotion {
            finalizeCommit(mediaId: dragged.mediaId, destinationRow: originRow, index: originIndex)
            return
        }

        let originCenter = slotLocalCenter(rowId: originRow, index: originIndex)
        landingGeneration += 1
        let generation = landingGeneration
        pendingLanding = (mediaId: dragged.mediaId, destinationRow: originRow, index: originIndex)

        withAnimation(.spring(duration: 0.28, bounce: 0.14), completionCriteria: .logicallyComplete) {
            targetRowId = originRow
            targetIndex = originIndex
            isDragging = false
            isLanding = true
            overlayModel.isLanding = true
            overlayModel.position = originCenter
            overlayModel.liftYOffset = 0
            overlayModel.scale = 1.0
            overlayModel.tiltDegrees = 0
            overlayModel.shadowStrength = 0
        } completion: {
            guard landingGeneration == generation else { return }
            landingWatchdogTask?.cancel()
            landingWatchdogTask = nil
            pendingLanding = nil
            finalizeCommit(mediaId: dragged.mediaId, destinationRow: originRow, index: originIndex)
        }
    }

    private func cancelDragImmediately() {
        dragSessionId += 1
        landingWatchdogTask?.cancel()
        landingWatchdogTask = nil
        if let pending = pendingLanding {
            landingGeneration += 1
            pendingLanding = nil
            finalizeCommit(mediaId: pending.mediaId, destinationRow: pending.destinationRow, index: pending.index)
            return
        }
        guard isDragging || isLanding || activeDraggedItem != nil || overlayModel.isVisible else { return }
        landingGeneration += 1
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            activeDraggedItem = nil
            draggedFromRowId = nil
            targetRowId = nil
            isDragging = false
            isLanding = false
            isDraggingActive = false
            overlayModel.reset()
        }
    }

    // MARK: - Точный аналитический расчёт центра целевого слота (не зависит от промежуточных кадров)

    private func restingSlotCount(for rowId: String, targetRow: String, draggedId: String?) -> Int {
        let sourceItems: [TierListItem] = {
            if rowId == TierBoardPolicy.pool { return unranked }
            return rows.first(where: { $0.id == rowId })?.items ?? []
        }()
        let otherCount = draggedId.map { id in
            sourceItems.filter { $0.mediaId != id }.count
        } ?? sourceItems.count
        return otherCount + (targetRow == rowId ? 1 : 0)
    }

    private func slotLocalCenter(rowId: String, index: Int) -> CGPoint {
        let stepX = posterWidth + itemSpacing
        let stepY = posterHeight + itemSpacing
        let col = index % columnsCount
        let line = index / columnsCount

        let x = gridLeadingX + CGFloat(col) * stepX + posterWidth * 0.5
        let draggedId = activeDraggedItem?.mediaId

        var cursorY: CGFloat = 0
        for (idx, row) in rows.enumerated() {
            let slotCount = restingSlotCount(for: row.id, targetRow: rowId, draggedId: draggedId)
            let rowGridH = gridHeight(forSlotCount: slotCount)
            if row.id == rowId {
                let y = cursorY + rowInnerPadding + CGFloat(line) * stepY + posterHeight * 0.5
                return CGPoint(x: x, y: y)
            }
            cursorY += rowGridH + rowInnerPadding * 2
            if idx < rows.count - 1 {
                cursorY += rowSpacing
            }
        }

        if !rows.isEmpty {
            cursorY += rowSpacing
        }
        cursorY += poolTopPadding + poolHeaderHeight + poolHeaderSpacing
        let y = cursorY + rowInnerPadding + CGFloat(line) * stepY + posterHeight * 0.5
        return CGPoint(x: x, y: y)
    }

    // MARK: - Симметричный hit-test по строкам и колонкам (одинаковый триггер во все 4 стороны)

    private func findTargetRow(at aimPoint: CGPoint) -> String? {
        guard !rowGeometries.isEmpty else { return targetRowId ?? rows.first?.id ?? TierBoardPolicy.pool }

        // Симметричный гистерезис ±4pt вокруг текущей строки (при зазоре 10pt между строками)
        if let currentId = targetRowId,
           let currentRow = rowGeometries.first(where: { $0.rowId == currentId }),
           aimPoint.y >= currentRow.frame.minY - 4,
           aimPoint.y <= currentRow.frame.maxY + 4 {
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
        let halfGap = itemSpacing * 0.5
        let maxLine = otherCount / columnsCount

        // Симметричный гистерезис ±5pt: одинаковая дистанция переключения влево, вправо, вверх и вниз
        if targetRowId == rowId {
            let currentIdx = min(otherCount, max(0, targetIndex))
            let curCol = currentIdx % columnsCount
            let curLine = currentIdx / columnsCount
            let deadband: CGFloat = 5
            let minX = CGFloat(curCol) * stepX - halfGap - deadband
            let maxX = CGFloat(curCol + 1) * stepX - halfGap + deadband
            let minY = CGFloat(curLine) * stepY - halfGap - deadband
            let maxY = CGFloat(curLine + 1) * stepY - halfGap + deadband

            let maxColOnCurLine = (curLine == maxLine) ? (otherCount % columnsCount) : (columnsCount - 1)
            let withinX = (curCol == 0 ? true : localX >= minX) &&
                          (curCol >= maxColOnCurLine ? true : localX <= maxX)
            let withinY = (curLine == 0 ? true : localY >= minY) &&
                          (curLine >= maxLine ? true : localY <= maxY)
            if withinX && withinY {
                return currentIdx
            }
        }

        // Точная граница по центру зазора между карточками (100% симметрия влево/вправо и вверх/вниз)
        let line = min(maxLine, max(0, Int(floor((localY + halfGap) / stepY))))
        let rawCol = Int(floor((localX + halfGap) / stepX))
        let maxColOnLine = (line == maxLine) ? (otherCount % columnsCount) : (columnsCount - 1)
        let col = min(maxColOnLine, max(0, rawCol))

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

// MARK: - Единый UIKit-распознаватель перетаскивания с синхронным чтением координат доски

private struct BoardDragGestureHost: UIViewRepresentable {
    var onHitTestItem: (CGPoint) -> (TierListItem, String, CGRect)?
    var onLift: (TierListItem, String, CGRect, CGPoint, CGPoint?) -> Void
    var onMove: (CGPoint, CGPoint?) -> Void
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
        var onHitTestItem: (CGPoint) -> (TierListItem, String, CGRect)?
        var onLift: (TierListItem, String, CGRect, CGPoint, CGPoint?) -> Void
        var onMove: (CGPoint, CGPoint?) -> Void
        var onDrop: () -> Void
        var onCancel: () -> Void

        private weak var anchorView: UIView?
        private weak var attachedScrollView: UIScrollView?
        private weak var cachedWindow: UIWindow?
        private var recognizer: UILongPressGestureRecognizer?
        private var pendingHit: (TierListItem, String, CGRect)?
        private(set) var isDraggingActive = false
        private let autoScroller = TierListAutoScroller()
        private var lastWindowPoint: CGPoint = .zero
        private var inactiveObserver: NSObjectProtocol?

        init(
            onHitTestItem: @escaping (CGPoint) -> (TierListItem, String, CGRect)?,
            onLift: @escaping (TierListItem, String, CGRect, CGPoint, CGPoint?) -> Void,
            onMove: @escaping (CGPoint, CGPoint?) -> Void,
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
            self.anchorView = anchor
            guard let scrollView = anchor.findParentScrollView() else { return }
            if attachedScrollView === scrollView, recognizer != nil { return }
            detach()

            let rec = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            rec.minimumPressDuration = 0.18
            rec.allowableMovement = 10
            rec.cancelsTouchesInView = true
            rec.delegate = self
            scrollView.addGestureRecognizer(rec)

            self.anchorView = anchor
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
            anchorView = nil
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

        private func liveBoardOrigin(in window: UIWindow) -> CGPoint? {
            guard let anchor = anchorView, anchor.window != nil else { return nil }
            return anchor.convert(.zero, to: window)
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
                guard let (item, sourceRowId, cardFrame) = pendingHit ?? onHitTestItem(windowPoint) else { return }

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

                onLift(item, sourceRowId, cardFrame, windowPoint, liveBoardOrigin(in: window))

            case .changed:
                guard isDraggingActive, let window = activeWindow else { return }
                let windowPoint = gesture.location(in: window)
                lastWindowPoint = windowPoint
                autoScroller.updateTouch(pointInWindow: windowPoint, window: window)
                onMove(windowPoint, liveBoardOrigin(in: window))

            case .ended:
                finishDrag(cancelled: false)

            case .cancelled, .failed:
                finishDrag(cancelled: true)

            default:
                break
            }
        }

        private func handleAutoScrollTick() {
            guard isDraggingActive, let window = attachedScrollView?.window ?? cachedWindow ?? activeKeyWindow() else { return }
            onMove(lastWindowPoint, liveBoardOrigin(in: window))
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

    /// Ранее опубликованные тир-листы в базе хранят блеклые пастельные hex-коды старой палитры.
    /// Проецируем их на насыщенные цвета Apple Dark Palette при рендеринге, чтобы старые
    /// опубликованные списки выглядели так же ярко и сочно, как новые в редакторе.
    private static let legacyPastelMap: [String: String] = [
        "FF7F7F": "FF453A",
        "FFBF7F": "FF9F0A",
        "FFDF7F": "FFD60A",
        "FFFF7F": "30D158",
        "BFFF7F": "0A84FF",
        "7FFF7F": "30D158",
        "7FFFFF": "64D2FF",
        "7FBFFF": "0A84FF",
        "7F7FFF": "5E5CE6",
        "BF7FFF": "BF5AF2",
        "FF7FFF": "FF375F",
        "BFBFBF": "8E8E93"
    ]

    static func displayHex(for hex: String) -> String {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).uppercased()
        return legacyPastelMap[cleaned] ?? cleaned
    }
}
