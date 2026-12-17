// ContinueWatching Engine v2.2
import SwiftUI
import UIKit

struct ContinueView: View {
    @StateObject private var viewModel = ContinueViewModel()
    @ObservedObject private var mediaOverrides = MediaOverridesRepository.shared
    @AppStorage("posterQuality") private var posterQuality: PosterQuality = .high
    @State private var selectedCategory: MediaCollectionCategory = {
        UserContextMemory.load(forKey: UserContextMemory.continueCategoryKey)
            .flatMap(MediaCollectionCategory.init(rawValue:)) ?? .all
    }()
    @State private var requestedCategory: MediaCollectionCategory? = nil
    @State private var headerCategory: MediaCollectionCategory? = nil
    @State private var hasValidatedSavedCategory = false

    private var categoryCounts: [MediaCollectionCategory: Int] {
        MediaCollectionCategory.counts(
            for: viewModel.items,
            mediaType: \.normalizedMediaType,
            title: \.title
        )
    }

    var body: some View {
        NavigationStack {
            Group {
                if viewModel.items.isEmpty && !viewModel.isLoading {
                    ContinueEmptyState()
                } else {
                    ContinueCategoryContentView(
                        selectedCategory: $selectedCategory,
                        requestedCategory: $requestedCategory,
                        headerCategory: $headerCategory,
                        viewModel: viewModel
                    )
                }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    if !viewModel.items.isEmpty || selectedCategory != .all {
                        let displayedCategory = headerCategory ?? selectedCategory
                        ToolbarSectionMenu(
                            options: MediaCollectionCategory.allCases,
                            selection: selectedCategory,
                            displayedOption: displayedCategory,
                            counts: categoryCounts,
                            style: .titled("Продолжить"),
                            accessibilityLabelText: "Продолжить, раздел: \(displayedCategory.menuTitle)"
                        ) { category in
                            requestedCategory = category
                        }
                    } else {
                        ToolbarScreenTitle("Продолжить")
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .onChange(of: selectedCategory) { _, newValue in
                UserContextMemory.save(newValue.rawValue, forKey: UserContextMemory.continueCategoryKey)
            }
            .overlay {
                if viewModel.isLoading && viewModel.items.isEmpty {
                    ProgressView()
                        .controlSize(.large)
                }
            }
            .onChange(of: viewModel.items.isEmpty) { _, isEmpty in
                if isEmpty && !viewModel.isLoading && selectedCategory != .all {
                    headerCategory = nil
                    selectedCategory = .all
                }
            }
            .onChange(of: viewModel.items.count) { _, total in
                guard !hasValidatedSavedCategory, !viewModel.isLoading, total > 0 else { return }
                hasValidatedSavedCategory = true
                let resolved = UserContextMemory.resolveNonEmptyCategory(
                    saved: selectedCategory,
                    fallback: .all,
                    countInSaved: categoryCounts[selectedCategory] ?? 0,
                    totalCount: total
                )
                if resolved != selectedCategory {
                    headerCategory = nil
                    selectedCategory = resolved
                }
            }
            .autoRetryOnReconnect(when: viewModel.items.isEmpty || viewModel.hasMissingMetadata) {
                await CloudSyncService.shared.syncAllDataAsync()
                await viewModel.reload()
            }
            .onAppear {
                Task {
                    await viewModel.reload()
                    validateSavedCategoryIfNeeded()
                    let syncBefore = CloudSyncService.shared.lastSyncDate
                    let fingerprintBefore = viewModel.progressStoreFingerprint()
                    await CloudSyncService.shared.syncAllDataAsync()
                    if CloudSyncService.shared.lastSyncDate != syncBefore
                        || viewModel.progressStoreFingerprint() != fingerprintBefore {
                        await viewModel.reload()
                        validateSavedCategoryIfNeeded()
                    }
                }
            }
            .fullScreenCover(item: $viewModel.activePresentation, onDismiss: {
                viewModel.activePresentation = nil
                AppDelegate.lockToPortrait()
                Task {
                    await viewModel.reload()
                }
            }) { presentation in
                if presentation.isReady, let playback = presentation.route {
                    PlayerView(
                        iframeUrl: playback.iframeUrl,
                        fallbackTitle: playback.title,
                        kpId: playback.kpId,
                        season: playback.season,
                        episode: playback.episode,
                        selectedVoiceover: playback.voiceover,
                        directStreamUrl: playback.streamUrl,
                        voices: playback.voices,
                        subtitles: playback.subtitles,
                        initialQuality: playback.initialQuality,
                        seriesResult: playback.seriesResult,
                        customHeaders: playback.customHeaders,
                        mediaKey: playback.mediaKey,
                        tmdbId: playback.tmdbId,
                        posterUrl: playback.posterUrl,
                        backdropUrl: playback.backdropUrl,
                        logoUrl: playback.logoUrl,
                        streamSource: playback.streamSource,
                        episodeSubtitles: playback.episodeSubtitles
                    )
                    .preferredColorScheme(.dark)
                    .environment(\.colorScheme, .dark)
                } else {
                    ZStack {
                        Color.black.edgesIgnoringSafeArea(.all)
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(1.5)
                    }
                    .preferredColorScheme(.dark)
                    .environment(\.colorScheme, .dark)
                }
            }
            .alert("Не удалось начать воспроизведение", isPresented: launchErrorBinding) {
                Button("Понятно", role: .cancel) {
                    viewModel.launchErrorMessage = nil
                }
            } message: {
                Text(viewModel.launchErrorMessage ?? "")
            }
        }
    }

    private func validateSavedCategoryIfNeeded() {
        guard !hasValidatedSavedCategory, !viewModel.isLoading, !viewModel.items.isEmpty else { return }
        hasValidatedSavedCategory = true
        let resolved = UserContextMemory.resolveNonEmptyCategory(
            saved: selectedCategory,
            fallback: .all,
            countInSaved: categoryCounts[selectedCategory] ?? 0,
            totalCount: viewModel.items.count
        )
        if resolved != selectedCategory {
            headerCategory = nil
            selectedCategory = resolved
        }
    }

    private var launchErrorBinding: Binding<Bool> {
        Binding(
            get: { viewModel.launchErrorMessage != nil },
            set: { isPresented in
                if !isPresented {
                    viewModel.launchErrorMessage = nil
                }
            }
        )
    }
}

private struct ContinueCategoryContentView: View {
    @Binding var selectedCategory: MediaCollectionCategory
    @Binding var requestedCategory: MediaCollectionCategory?
    @Binding var headerCategory: MediaCollectionCategory?
    @ObservedObject var viewModel: ContinueViewModel

    @State private var metrics = HorizontalGalleryMetricsBox<MediaCollectionCategory>()
    @State private var viewportWidth: CGFloat = HorizontalGalleryScrollMetrics.portraitScreenWidth
    @State private var viewportHeight: CGFloat = max(320, HorizontalGalleryScrollMetrics.portraitScreenHeight - 190)

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                Color.clear.frame(height: 0).id("continue-scroll-top")

                ContinueGalleryStageView(
                    selectedCategory: $selectedCategory,
                    requestedCategory: $requestedCategory,
                    headerCategory: $headerCategory,
                    viewModel: viewModel,
                    pageWidth: viewportWidth,
                    emptyStateHeight: max(280, viewportHeight - 24),
                    metrics: metrics,
                    swipe: metrics.swipe,
                    scrollProxy: scrollProxy
                )
                .padding(.vertical, 12)
            }
            .onScrollGeometryChange(for: HorizontalGalleryScrollMetrics.self) { geometry in
                HorizontalGalleryScrollMetrics.from(geometry)
            } action: { _, newMetrics in
                guard metrics.apply(newMetrics) else { return }
                if abs(viewportWidth - newMetrics.width) > 1 {
                    viewportWidth = newMetrics.width
                }
                if abs(viewportHeight - newMetrics.viewportHeight) > 1 {
                    viewportHeight = newMetrics.viewportHeight
                }
            }
            .scrollIndicators(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .refreshable {
                await CloudSyncService.shared.syncAllDataAsync(force: true)
                await viewModel.reload(forceMetadataRefresh: true)
            }
        }
    }
}

private struct ContinueGalleryStageView: View {
    @Binding var selectedCategory: MediaCollectionCategory
    @Binding var requestedCategory: MediaCollectionCategory?
    @Binding var headerCategory: MediaCollectionCategory?
    @ObservedObject var viewModel: ContinueViewModel
    let pageWidth: CGFloat
    let emptyStateHeight: CGFloat
    let metrics: HorizontalGalleryMetricsBox<MediaCollectionCategory>
    @ObservedObject var swipe: HorizontalGallerySwipeController<MediaCollectionCategory>
    let scrollProxy: ScrollViewProxy

    var body: some View {
        let all = MediaCollectionCategory.allCases
        let activeCategory = selectedCategory
        let pageWidth = max(1, self.pageWidth)
        let fullPageHeight = max(HorizontalGalleryScrollMetrics.portraitScreenHeight, metrics.fullHeight)
        let stepStride = pageWidth + HorizontalGallerySwipeController<MediaCollectionCategory>.pageGap
        let offset = swipe.effectiveOffset(current: activeCategory, in: all, pageWidth: pageWidth)

        ZStack(alignment: .topLeading) {
            ForEach(swipe.visibleCategories(current: activeCategory, in: all), id: \.self) { cat in
                let isActive = cat == activeCategory
                let catItems = cat.filter(viewModel.items, mediaType: \.normalizedMediaType, title: \.title)
                let hasContent = !viewModel.items.isEmpty && !catItems.isEmpty
                let rawSavedY = isActive ? 0 : (metrics.savedScrollOffsets[cat] ?? 0)
                let savedY = hasContent ? rawSavedY : 0
                let topBleed = metrics.topBleed(isActive: isActive, savedY: savedY, extraTopMargin: 12)
                let xPos = isActive ? offset : (offset + (swipe.slideDirection > 0 ? stepStride : -stepStride))
                let yPos = isActive ? 0 : (metrics.topOffset - topBleed)
                let clipHeight: CGFloat? = isActive ? nil : (fullPageHeight + topBleed)

                EquatableView(
                    content: ContinueCategoryPageView(
                        category: cat,
                        hasAnyItems: !viewModel.items.isEmpty,
                        items: catItems,
                        isLaunching: viewModel.isLaunching,
                        emptyStateHeight: emptyStateHeight,
                        onResume: { item in
                            Task {
                                await viewModel.resume(item)
                            }
                        },
                        onMarkCurrentEpisodeWatched: { item in
                            viewModel.markCurrentEpisodeWatched(item)
                        },
                        onMarkEntireSeriesWatched: { item in
                            viewModel.markEntireSeriesWatched(item)
                        },
                        onMarkAsWatched: { item in
                            viewModel.markAsWatched(item)
                        },
                        onRemoveFromHistory: { item in
                            viewModel.removeFromHistory(item)
                        },
                        onResetCategory: {
                            requestedCategory = .all
                        }
                    )
                )
                .offset(y: isActive ? 0 : -(savedY - topBleed))
                .frame(width: pageWidth, height: clipHeight, alignment: .top)
                .clipped()
                .allowsHitTesting(isActive)
                .offset(x: xPos, y: yPos)
            }
        }
        .background(
            HorizontalGallerySwipeAttachment(
                onBegan: { translationX in
                    swipe.handlePanBegan(
                        translationX,
                        metrics: metrics,
                        current: selectedCategory,
                        in: all,
                        pageWidth: pageWidth,
                        onPreviewCandidate: { candidate, _ in
                            if let candidate {
                                if headerCategory != candidate {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                        headerCategory = candidate
                                    }
                                }
                            } else if headerCategory != nil {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    headerCategory = nil
                                }
                            }
                        },
                        isStillCurrent: { target in
                            selectedCategory == target
                        },
                        onCommitState: { target in
                            headerCategory = nil
                            selectedCategory = target
                        }
                    )
                },
                onChanged: { translationX in
                    swipe.handlePanChanged(
                        translationX,
                        metrics: metrics,
                        current: selectedCategory,
                        in: all,
                        pageWidth: pageWidth,
                        onPreviewCandidate: { candidate, _ in
                            if let candidate {
                                if headerCategory != candidate {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                        headerCategory = candidate
                                    }
                                }
                            } else if headerCategory != nil {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    headerCategory = nil
                                }
                            }
                        },
                        isStillCurrent: { target in
                            selectedCategory == target
                        },
                        onCommitState: { target in
                            headerCategory = nil
                            selectedCategory = target
                        }
                    )
                },
                onEnded: { translationX, velocityX, didFinish in
                    swipe.handlePanEnded(
                        translationX,
                        velocityX: velocityX,
                        didFinish: didFinish,
                        metrics: metrics,
                        current: selectedCategory,
                        in: all,
                        pageWidth: pageWidth,
                        onPrepareCommitHeader: { target in
                            if headerCategory != target {
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                                    headerCategory = target
                                }
                            }
                        },
                        onPrepareCancelHeader: {
                            if headerCategory != nil {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    headerCategory = nil
                                }
                            }
                        },
                        isStillCurrent: { target in
                            selectedCategory == target
                        },
                        onCommitState: { target in
                            headerCategory = nil
                            selectedCategory = target
                        }
                    )
                },
                onScrollViewFound: { sv in
                    if swipe.attachedScrollView !== sv {
                        swipe.attachedScrollView = sv
                    }
                },
                onWindowDismiss: {
                    if swipe.dragOffset != 0 || swipe.slideDirection != 0 {
                        swipe.resetImmediately {
                            headerCategory = nil
                        }
                    }
                }
            )
        )
        .onChange(of: requestedCategory) { _, target in
            guard let target else { return }
            requestedCategory = nil
            swipe.handleRequestedCategoryChange(
                to: target,
                metrics: metrics,
                current: selectedCategory,
                in: all,
                scrollToTop: {
                    withAnimation(.easeOut(duration: 0.22)) {
                        scrollProxy.scrollTo("continue-scroll-top", anchor: .top)
                    }
                },
                onPrepareCommitHeader: { next in
                    if headerCategory != next {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                            headerCategory = next
                        }
                    }
                },
                isStillCurrent: { next in
                    selectedCategory == next
                },
                onCommitState: { next in
                    headerCategory = nil
                    selectedCategory = next
                }
            )
        }
    }
}

private struct ContinueCategoryPageView: View, Equatable {
    private struct ItemSignature: Equatable {
        let id: String
        let positionSec: Double
        let durationSec: Double
        let season: Int?
        let episode: Int?
        let isNextEpisode: Bool
        let title: String
        let imageURL: URL?
        let logoUrl: String?
    }

    let category: MediaCollectionCategory
    let hasAnyItems: Bool
    let items: [ContinueWatchingItem]
    let isLaunching: Bool
    let emptyStateHeight: CGFloat
    let onResume: (ContinueWatchingItem) -> Void
    let onMarkCurrentEpisodeWatched: (ContinueWatchingItem) -> Void
    let onMarkEntireSeriesWatched: (ContinueWatchingItem) -> Void
    let onMarkAsWatched: (ContinueWatchingItem) -> Void
    let onRemoveFromHistory: (ContinueWatchingItem) -> Void
    let onResetCategory: () -> Void

    private let signatures: [ItemSignature]

    init(
        category: MediaCollectionCategory,
        hasAnyItems: Bool,
        items: [ContinueWatchingItem],
        isLaunching: Bool,
        emptyStateHeight: CGFloat,
        onResume: @escaping (ContinueWatchingItem) -> Void,
        onMarkCurrentEpisodeWatched: @escaping (ContinueWatchingItem) -> Void,
        onMarkEntireSeriesWatched: @escaping (ContinueWatchingItem) -> Void,
        onMarkAsWatched: @escaping (ContinueWatchingItem) -> Void,
        onRemoveFromHistory: @escaping (ContinueWatchingItem) -> Void,
        onResetCategory: @escaping () -> Void
    ) {
        self.category = category
        self.hasAnyItems = hasAnyItems
        self.items = items
        self.isLaunching = isLaunching
        self.emptyStateHeight = emptyStateHeight
        self.onResume = onResume
        self.onMarkCurrentEpisodeWatched = onMarkCurrentEpisodeWatched
        self.onMarkEntireSeriesWatched = onMarkEntireSeriesWatched
        self.onMarkAsWatched = onMarkAsWatched
        self.onRemoveFromHistory = onRemoveFromHistory
        self.onResetCategory = onResetCategory
        self.signatures = items.map { item in
            ItemSignature(
                id: item.id,
                positionSec: item.record.positionSec,
                durationSec: item.record.durationSec,
                season: item.record.season,
                episode: item.record.episode,
                isNextEpisode: item.isNextEpisode,
                title: item.title,
                imageURL: item.imageURL,
                logoUrl: item.logoUrl
            )
        }
    }

    static func == (lhs: ContinueCategoryPageView, rhs: ContinueCategoryPageView) -> Bool {
        lhs.category == rhs.category &&
        lhs.hasAnyItems == rhs.hasAnyItems &&
        lhs.isLaunching == rhs.isLaunching &&
        lhs.emptyStateHeight == rhs.emptyStateHeight &&
        lhs.signatures == rhs.signatures
    }

    var body: some View {
        Group {
            if !hasAnyItems {
                Color.clear
                    .frame(height: 1)
            } else if items.isEmpty {
                AppEmptyStateView(
                    icon: category.menuIcon,
                    title: "В разделе «\(category.menuTitle)» пусто",
                    description: "Недосмотренные тайтлы из этой категории появятся здесь.",
                    action: .init(label: "Показать все", style: .glass) {
                        onResetCategory()
                    }
                )
                .frame(height: emptyStateHeight)
            } else {
                LazyVStack(spacing: 16) {
                    ForEach(items) { item in
                        Button {
                            onResume(item)
                        } label: {
                            EquatableView(content: ContinueWatchingCard(item: item))
                        }
                        .buttonStyle(.cardPress)
                        .disabled(isLaunching)
                        .contextMenu {
                            Group {
                                NavigationLink(destination: DetailsView(movieId: item.metadata?.detailsId ?? (item.kpId > 0 ? "kp_\(item.kpId)" : item.rootMediaKey), mediaType: item.metadata?.type, navigationTransitionID: nil, navigationTransitionNamespace: nil)) {
                                    Label("Подробнее", systemImage: "info.circle")
                                }
                                if item.record.isEpisode {
                                    Button {
                                        onMarkCurrentEpisodeWatched(item)
                                    } label: {
                                        Label("Серия просмотрена", systemImage: "checkmark.circle")
                                    }
                                    Button {
                                        onMarkEntireSeriesWatched(item)
                                    } label: {
                                        Label("Весь сериал просмотрен", systemImage: "eye")
                                    }
                                } else {
                                    Button {
                                        onMarkAsWatched(item)
                                    } label: {
                                        Label("Отметить просмотренным", systemImage: "eye")
                                    }
                                }
                                Button(role: .destructive) {
                                    onRemoveFromHistory(item)
                                } label: {
                                    Label("Удалить из истории", systemImage: "trash")
                                }
                            }
                            .tint(nil)
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }
}

private struct ContinueWatchingItem: Identifiable {
    let record: PlaybackProgressRecord
    let metadata: PlaybackMediaMetadata?
    /// Труе если это следующий эпизод (предыдущий был досмотрен).
    let isNextEpisode: Bool

    var id: String { record.mediaId }

    var rootMediaKey: String { record.rootMediaKey }

    var kpId: Int { record.kpId }

    var tmdbId: Int? { record.tmdbId ?? metadata?.tmdbId }

    var title: String {
        metadata?.title ?? "Без названия"
    }

    var normalizedMediaType: String {
        if record.isEpisode {
            return "tv"
        }
        if let raw = metadata?.type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if raw == "tv" || raw == "serial" || raw == "series" {
                return "tv"
            }
            if raw == "movie" || raw == "film" {
                return "movie"
            }
        }
        return "movie"
    }

    var posterUrl: String? {
        let key = record.rootMediaKey
        if let item = MediaOverridesRepository.shared.override(for: key, tmdbId: tmdbId, kpId: kpId, type: metadata?.type),
           let chosen = item.artworkURL(item.posterUrl) { return chosen }
        return metadata?.posterUrl
    }

    var backdropUrl: String? {
        let key = record.rootMediaKey
        if let item = MediaOverridesRepository.shared.override(for: key, tmdbId: tmdbId, kpId: kpId, type: metadata?.type),
           let chosen = item.artworkURL(item.backdropUrl) { return chosen }
        return metadata?.backdropUrl
    }

    var logoUrl: String? {
        let key = record.rootMediaKey
        if let item = MediaOverridesRepository.shared.override(for: key, tmdbId: tmdbId, kpId: kpId, type: metadata?.type),
           let chosen = item.artworkURL(item.logoUrl) { return chosen }
        return metadata?.logoUrl
    }

    var progressFraction: Double {
        record.progressFraction
    }

    var subtitle: String? {
        if let season = record.season, let episode = record.episode {
            return "Сезон \(season), серия \(episode)"
        }
        return nil
    }

    var progressText: String {
        "\(ContinueTimeFormatter.playback(record.positionSec)) / \(ContinueTimeFormatter.playback(record.durationSec))"
    }

    var remainingText: String? {
        let remaining = max(record.durationSec - record.positionSec, 0)
        guard remaining > 60 else { return nil }
        return "Осталось \(ContinueTimeFormatter.shortDuration(remaining))"
    }

    var imageURL: URL? {
        let isLowQuality = UserDefaults.standard.string(forKey: "posterQuality") == "low"
        if let urlStr = backdropUrl ?? posterUrl, !urlStr.isEmpty {
            let finalUrlStr = adjustExternalImageUrl(urlStr: urlStr, isLowQuality: isLowQuality, isBackdrop: true)
            return URL(string: finalUrlStr)
        }
        return nil
    }

    @MainActor
    var voiceover: String? {
        if let v = record.voiceover, !v.isEmpty { return v }
        if let v = PlaybackProgressStore.shared.loadLastVoiceover(mediaKey: record.rootMediaKey), !v.isEmpty { return v }
        if record.kpId > 0, let v = PlaybackProgressStore.shared.loadLastVoiceover(kpId: record.kpId, source: "alloha"), !v.isEmpty { return v }
        let statsKey = record.kpId > 0 ? "kp_\(record.kpId)" : record.rootMediaKey
        let communityVoices = PlaybackAnalyticsService.shared.cachedCommunityPopularVoices(for: statsKey)
        if let c = communityVoices.first(where: { !$0.isEmpty && !isPlaceholderAudioTrackName($0) }) { return c }
        if statsKey != record.rootMediaKey,
           let c = PlaybackAnalyticsService.shared.cachedCommunityPopularVoices(for: record.rootMediaKey).first(where: { !$0.isEmpty && !isPlaceholderAudioTrackName($0) }) {
            return c
        }
        if let g = UserDefaults.standard.string(forKey: "alloha_last_translation_name"), !isOriginalOrEnglishTranslation(g) { return g }
        return nil
    }
}

@MainActor
private final class ContinueViewModel: ObservableObject {
    @Published var items: [ContinueWatchingItem] = []
    @Published var isLoading = false
    @Published var isLaunching = false
    @Published var launchingTitle: String?
    @Published var activePresentation: ContinuePresentation?
    @Published var launchErrorMessage: String?

    private let store = PlaybackProgressStore.shared
    private var metadataBackfillAttempted = Set<String>()
    private var lastMissingMetadataKeys = Set<String>()
    private var isReloading = false
    private var hasPendingReload = false
    private var pendingForceMetadataRefresh = false

    var hasMissingMetadata: Bool {
        !lastMissingMetadataKeys.isEmpty
    }

    func progressStoreFingerprint() -> String {
        let records = store.listProgressRecords()
        let latestMs = records.map(\.updatedAtMs).max() ?? 0
        return "\(records.count)|\(latestMs)"
    }

    init() {
        let records = filteredRecords()
        let (initialItems, _) = makeItems(from: records)
        self.items = initialItems
    }

    func reload(forceMetadataRefresh: Bool = false) async {
        if isReloading {
            hasPendingReload = true
            pendingForceMetadataRefresh = pendingForceMetadataRefresh || forceMetadataRefresh
            return
        }
        isReloading = true
        var currentForceMetadata = forceMetadataRefresh

        repeat {
            hasPendingReload = false
            let showSpinner = items.isEmpty
            if showSpinner {
                isLoading = true
            }

            let records = filteredRecords()
            let (initialItems, missingMetadataKeys) = makeItems(from: records)
            lastMissingMetadataKeys = missingMetadataKeys
            if itemsChanged(items, initialItems) {
                items = initialItems
            }
            if isLoading {
                isLoading = false
            }
            prefetchArtwork(for: items)

            let keysToRefresh: Set<String>
            if currentForceMetadata {
                keysToRefresh = Set(initialItems.map(\.rootMediaKey))
            } else {
                keysToRefresh = missingMetadataKeys.subtracting(metadataBackfillAttempted)
            }

            if !keysToRefresh.isEmpty {
                await backfillMetadata(for: keysToRefresh, records: records)

                let freshRecords = filteredRecords()
                let (refreshedItems, remainingMissing) = makeItems(from: freshRecords)
                lastMissingMetadataKeys = remainingMissing
                if itemsChanged(items, refreshedItems) {
                    items = refreshedItems
                }
                prefetchArtwork(for: items)
            }

            currentForceMetadata = pendingForceMetadataRefresh
            pendingForceMetadataRefresh = false
        } while hasPendingReload

        isReloading = false
        if isLoading {
            isLoading = false
        }
    }

    private func itemsChanged(_ lhs: [ContinueWatchingItem], _ rhs: [ContinueWatchingItem]) -> Bool {
        guard lhs.count == rhs.count else { return true }
        for (a, b) in zip(lhs, rhs) {
            if a.id != b.id ||
               a.record.positionSec != b.record.positionSec ||
               a.record.durationSec != b.record.durationSec ||
               a.record.season != b.record.season ||
               a.record.episode != b.record.episode ||
               a.isNextEpisode != b.isNextEpisode ||
               a.title != b.title ||
               a.normalizedMediaType != b.normalizedMediaType ||
               a.imageURL != b.imageURL ||
               a.logoUrl != b.logoUrl {
                return true
            }
        }
        return false
    }

    private func prefetchArtwork(for items: [ContinueWatchingItem]) {
        var urls: [URL] = []
        urls.reserveCapacity(items.count * 2)
        for item in items {
            if let imgUrl = item.imageURL {
                urls.append(imgUrl)
            }
            if let logoStr = item.logoUrl, let logoUrl = URL(string: logoStr) {
                urls.append(logoUrl)
            }
        }
        if !urls.isEmpty {
            ImageCache.prefetch(urls: urls)
        }
    }

    private func filteredRecords() -> [PlaybackProgressRecord] {
        store.listProgressRecords()
            .filter { $0.updatedAtMs > 0 }
            .filter { $0.positionSec >= 5 || $0.watched }
            .sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    private func groupRecordsByEntity(_ records: [PlaybackProgressRecord]) -> [[PlaybackProgressRecord]] {
        var groups: [[PlaybackProgressRecord]] = []

        for record in records {
            let root = record.rootMediaKey
            let kp = record.kpId
            let tmdb = record.tmdbId
            let meta = store.loadMetadata(mediaKey: root) ?? (kp > 0 ? store.loadMetadata(kpId: kp) : nil)
            let effectiveKp = kp > 0 ? kp : (meta?.kpId ?? 0)
            let effectiveTmdb = tmdb ?? meta?.tmdbId
            let detailsId = meta?.detailsId

            let matchIndex = groups.firstIndex { group in
                group.contains { existing in
                    // 1. Literal root media key match
                    if existing.rootMediaKey == root { return true }

                    // 2. Kinopoisk ID match
                    if effectiveKp > 0 {
                        if existing.kpId > 0 && existing.kpId == effectiveKp { return true }
                        if let existMeta = store.loadMetadata(mediaKey: existing.rootMediaKey),
                           existMeta.kpId > 0 && existMeta.kpId == effectiveKp {
                            return true
                        }
                    }

                    // 3. TMDB ID match
                    if let effTmdb = effectiveTmdb, effTmdb > 0 {
                        if let existTmdb = existing.tmdbId, existTmdb == effTmdb { return true }
                        if let existMeta = store.loadMetadata(mediaKey: existing.rootMediaKey),
                           let emTmdb = existMeta.tmdbId, emTmdb == effTmdb {
                            return true
                        }
                    }

                    // 4. Details ID match
                    if let dId = detailsId, !dId.isEmpty {
                        if let existMeta = store.loadMetadata(mediaKey: existing.rootMediaKey),
                           existMeta.detailsId == dId {
                            return true
                        }
                    }

                    return false
                }
            }

            if let idx = matchIndex {
                groups[idx].append(record)
            } else {
                groups.append([record])
            }
        }

        return groups
    }

    private func makeItems(from records: [PlaybackProgressRecord]) -> ([ContinueWatchingItem], Set<String>) {
        let entityGroups = groupRecordsByEntity(records)
        var missingMetadataKeys = Set<String>()

        let items = entityGroups.compactMap { group -> ContinueWatchingItem? in
            // Deduplicate multiple records for the exact same episode or movie
            var dedupedByEpisode: [String: PlaybackProgressRecord] = [:]
            for r in group {
                let epKey = "\(r.season ?? 0)_\(r.episode ?? 0)"
                if let existing = dedupedByEpisode[epKey] {
                    if (r.watched && !existing.watched) || r.updatedAtMs > existing.updatedAtMs {
                        dedupedByEpisode[epKey] = r
                    }
                } else {
                    dedupedByEpisode[epKey] = r
                }
            }
            let dedupedGroup = Array(dedupedByEpisode.values)

            guard let latestRecord = dedupedGroup.max(by: { $0.updatedAtMs < $1.updatedAtMs }) else { return nil }

            // If the series has been explicitly marked as fully watched, do not display it
            if latestRecord.isEpisode && store.isSeriesMarkedWatched(mediaKey: latestRecord.rootMediaKey, kpId: latestRecord.kpId, tmdbId: latestRecord.tmdbId) {
                return nil
            }

            let displayRecord: PlaybackProgressRecord
            if latestRecord.watched, let nextRecord = nextEpisodeRecord(after: latestRecord, in: dedupedGroup, allRecords: records) {
                displayRecord = nextRecord
            } else if latestRecord.watched && latestRecord.isEpisode {
                if let virtualNext = virtualNextEpisodeRecord(after: latestRecord) {
                    displayRecord = virtualNext
                } else {
                    return nil
                }
            } else if !latestRecord.watched && latestRecord.positionSec >= 5 {
                displayRecord = latestRecord
            } else if latestRecord.watched {
                // Фильм досмотрен (>= 95%) — скрываем из «Продолжить»
                return nil
            } else {
                // Меньше 5 секунд — не показываем
                return nil
            }

            let metadata = store.loadMetadata(mediaKey: latestRecord.rootMediaKey)
                ?? (latestRecord.kpId > 0 ? store.loadMetadata(kpId: latestRecord.kpId) : nil)
                ?? (latestRecord.tmdbId.flatMap { $0 > 0 ? store.loadMetadata(mediaKey: "tmdb_\($0)") : nil })
            if metadata == nil || (metadata?.posterUrl == nil && metadata?.backdropUrl == nil) {
                missingMetadataKeys.insert(latestRecord.rootMediaKey)
            }
            return ContinueWatchingItem(
                record: displayRecord,
                metadata: metadata,
                isNextEpisode: displayRecord.mediaId != latestRecord.mediaId || (latestRecord.watched && displayRecord.isEpisode)
            )
        }
        .sorted { $0.record.updatedAtMs > $1.record.updatedAtMs }

        return (items, missingMetadataKeys)
    }

    /// Ищет запись следующего эпизода в уже просмотренной истории (пользователь открывал его).
    private func nextEpisodeRecord(
        after current: PlaybackProgressRecord,
        in group: [PlaybackProgressRecord],
        allRecords: [PlaybackProgressRecord]
    ) -> PlaybackProgressRecord? {
        guard let currentSeason = current.season, let currentEpisode = current.episode else { return nil }
        // Ищем в истории запись, которая идёт хронологически следующей после current
        return group
            .filter { !$0.watched }
            .filter { $0.positionSec >= 15 }
            .filter { record in
                guard let s = record.season, let e = record.episode else { return false }
                return (s == currentSeason && e > currentEpisode) || s > currentSeason
            }
            .min { lhs, rhs in
                let ls = lhs.season ?? 0; let le = lhs.episode ?? 0
                let rs = rhs.season ?? 0; let re = rhs.episode ?? 0
                return ls != rs ? ls < rs : le < re
            }
    }

    /// Создаёт виртуальную запись следующего эпизода (которого пользователь ещё не открывал).
    /// Используется, чтобы показать кнопку «Смотреть следующую серию», даже если записи нет в истории.
    private func virtualNextEpisodeRecord(after current: PlaybackProgressRecord) -> PlaybackProgressRecord? {
        guard let season = current.season, let episode = current.episode else { return nil }
        if store.isSeriesMarkedWatched(mediaKey: current.rootMediaKey, kpId: current.kpId, tmdbId: current.tmdbId) {
            return nil
        }
        let nextEpisode = episode + 1
        let nextMediaId = "\(current.rootMediaKey)_s\(season)_e\(nextEpisode)"
        return PlaybackProgressRecord(
            mediaId: nextMediaId,
            kpId: current.kpId,
            tmdbId: current.tmdbId,
            season: season,
            episode: nextEpisode,
            voiceover: current.voiceover,
            positionSec: 0,
            durationSec: 0,
            watched: false,
            updatedAtMs: current.updatedAtMs
        )
    }

    private func backfillMetadata(for keys: Set<String>, records: [PlaybackProgressRecord]) async {
        let tvRootKeys = Set(records.filter(\.isEpisode).map(\.rootMediaKey))
        for key in keys {
            let queryId: String
            if key.hasPrefix("kp_") {
                queryId = key
            } else if key.hasPrefix("tmdb_") {
                queryId = String(key.dropFirst(5))
            } else {
                queryId = key
            }
            let inferredType = tvRootKeys.contains(key) ? "tv" : "movie"
            do {
                if let details = try await MoviesRepository.shared.getDetails(id: queryId, type: inferredType) {
                    store.saveMetadata(details: details)
                    metadataBackfillAttempted.insert(key)
                }
            } catch {
                continue
            }
        }
    }

    func resume(_ item: ContinueWatchingItem) async {
        if isLaunching { return }

        isLaunching = true
        launchingTitle = item.title
        launchErrorMessage = nil
        
        let presId = abs(item.rootMediaKey.hashValue)
        // Показываем загрузочный экран плеера моментально
        activePresentation = ContinuePresentation(id: presId, isReady: false, title: item.title, route: nil)
        
        defer {
            isLaunching = false
            launchingTitle = nil
        }

        // Determine which source to try first:
        // 1. Last used source for this specific item (from store)
        // 2. User's preferred stream source setting from Settings
        let lastSource = store.loadLastStreamSource(mediaKey: item.rootMediaKey)
            ?? (item.kpId > 0 ? store.loadLastStreamSource(mediaKey: "kp_\(item.kpId)") : nil)
        let preferredSourceSetting = UserDefaults.standard.string(forKey: "preferredStreamSource") ?? MediaStreamSource.source1.rawValue
        let initialSource: MediaStreamSource = lastSource ?? (preferredSourceSetting == MediaStreamSource.source2.rawValue ? .source2 : .source1)

        let sourceKey = initialSource == .source2 ? "collaps" : "alloha"
        let hasSavedVoiceover = store.loadLastVoiceover(mediaKey: item.rootMediaKey, source: sourceKey) != nil
            || (item.kpId > 0 && store.loadLastVoiceover(kpId: item.kpId, source: sourceKey) != nil)
            || (item.record.voiceover?.isEmpty == false)
        let statsKey = item.kpId > 0 ? "kp_\(item.kpId)" : item.rootMediaKey
        let statsPreloadTask: Task<Void, Never>? = hasSavedVoiceover ? nil : Task {
            _ = await PlaybackAnalyticsService.shared.fetchMediaStats(mediaKey: statsKey)
        }

        var route: ContinuePlaybackRoute? = nil

        if initialSource == .source2 {
            // Try Backup (Collaps) first, fall back to Primary (Alloha)
            route = await resolveCollaps(for: item, statsPreloadTask: statsPreloadTask)
            if route == nil {
                route = await resolveAlloha(for: item, statsPreloadTask: statsPreloadTask)
            }
        } else {
            // Try Primary (Alloha) first, fall back to Backup (Collaps)
            route = await resolveAlloha(for: item, statsPreloadTask: statsPreloadTask)
            if route == nil {
                route = await resolveCollaps(for: item, statsPreloadTask: statsPreloadTask)
            }
        }

        guard let finalRoute = route else {
            activePresentation = nil
            launchErrorMessage = "Не удалось подобрать источник для продолжения просмотра."
            return
        }

        // Обновляем презентацию In-Place (ID тот же, поэтому SwiftUI просто обновит содержимое модального окна)
        activePresentation = ContinuePresentation(id: presId, isReady: true, title: item.title, route: finalRoute)
    }

    private func resolveAlloha(for item: ContinueWatchingItem, statsPreloadTask: Task<Void, Never>? = nil) async -> ContinuePlaybackRoute? {
        do {
            let isTv = (item.record.season != nil && item.record.season! > 0) || (item.record.episode != nil && item.record.episode! > 0) || (item.metadata?.type?.lowercased() == "tv") || (item.metadata?.type?.lowercased() == "serial") || (item.metadata?.type?.lowercased() == "series")
            let result = try await AllohaRepository.shared.fetchMedia(
                kpId: item.kpId > 0 ? item.kpId : nil,
                tmdbId: item.tmdbId,
                title: item.title,
                isTv: isTv
            )
            await statsPreloadTask?.value
            return makePlaybackRoute(
                for: item,
                result: result,
                source: .source1,
                customHeaders: nil,
                movieSubtitles: [],
                episodeSubtitles: [:]
            )
        } catch {
            return nil
        }
    }

    private func resolveCollaps(for item: ContinueWatchingItem, statsPreloadTask: Task<Void, Never>? = nil) async -> ContinuePlaybackRoute? {
        do {
            let isTv = (item.record.season != nil && item.record.season! > 0) || (item.record.episode != nil && item.record.episode! > 0) || (item.metadata?.type?.lowercased() == "tv") || (item.metadata?.type?.lowercased() == "serial") || (item.metadata?.type?.lowercased() == "series")
            guard let parseResult = try await CollapsRepository.shared.fetchMedia(
                kpId: item.kpId > 0 ? item.kpId : nil,
                imdbId: nil,
                title: item.title,
                isTv: isTv
            ) else {
                return nil
            }
            await statsPreloadTask?.value
            return makePlaybackRoute(
                for: item,
                result: parseResult.apiResult,
                source: .source2,
                customHeaders: CollapsRepository.streamHeaders,
                movieSubtitles: parseResult.movieSubtitles,
                episodeSubtitles: parseResult.episodeSubtitles
            )
        } catch {
            return nil
        }
    }

    private func makePlaybackRoute(
        for item: ContinueWatchingItem,
        result: AllohaApiResult,
        source: MediaStreamSource,
        customHeaders: [String: String]?,
        movieSubtitles: [PlaybackSubtitle],
        episodeSubtitles: [EpisodeKey: [PlaybackSubtitle]]
    ) -> ContinuePlaybackRoute? {
        let preferredQuality = preferredQualityForResume()
        let sourceKey = source == .source2 ? "collaps" : "alloha"
        let savedVoiceover = store.loadLastVoiceover(mediaKey: item.rootMediaKey, source: sourceKey)
            ?? (item.kpId > 0 ? store.loadLastVoiceover(kpId: item.kpId, source: sourceKey) : nil)
            ?? item.record.voiceover

        if result.isSerial {
            let targetSeason = item.record.season
                ?? store.loadLastSeason(mediaKey: item.rootMediaKey)
                ?? (item.kpId > 0 ? store.loadLastSeason(kpId: item.kpId) : nil)
                ?? result.seasons.first?.season

            guard let targetSeason else { return nil }

            let targetEpisode = item.record.episode
                ?? store.loadLastEpisode(mediaKey: item.rootMediaKey)
                ?? (item.kpId > 0 ? store.loadLastEpisode(kpId: item.kpId) : nil)

            var chosenSeason = result.seasons.first(where: { $0.season == targetSeason })
            var chosenEpisode = targetEpisode.flatMap { epNum in
                chosenSeason?.episodes.first(where: { $0.episode == epNum })
            }

            // Если запрашиваемый эпизод не найден (например, завершился сезон, и виртуальный эпизод +1 вышел за рамки),
            // то ищем хронологически следующий по всему сериалу.
            if chosenEpisode == nil, item.isNextEpisode, let epNum = targetEpisode {
                let lastWatchedEpisode = epNum - 1
                let allEpisodes = result.seasons
                    .flatMap { s in s.episodes }
                    .sorted { a, b in
                        if a.season != b.season {
                            return a.season < b.season
                        }
                        return a.episode < b.episode
                    }

                if let currentIndex = allEpisodes.firstIndex(where: { $0.season == targetSeason && $0.episode == lastWatchedEpisode }) {
                    let nextIndex = currentIndex + 1
                    if nextIndex < allEpisodes.count {
                        let nextEp = allEpisodes[nextIndex]
                        chosenSeason = result.seasons.first(where: { $0.season == nextEp.season })
                        chosenEpisode = nextEp
                    } else {
                        // Сериал полностью просмотрен — остаемся на последней просмотренной серии
                        chosenSeason = result.seasons.first(where: { $0.season == targetSeason })
                        chosenEpisode = chosenSeason?.episodes.first(where: { $0.episode == lastWatchedEpisode })
                    }
                }
            }

            let finalSeason = chosenSeason ?? result.seasons.first(where: { $0.season == targetSeason }) ?? result.seasons.first
            guard let finalSeason else { return nil }

            let finalEpisode = chosenEpisode ?? targetEpisode.flatMap { epNum in
                finalSeason.episodes.first(where: { $0.episode == epNum })
            } ?? finalSeason.episodes.first

            guard let finalEpisode else { return nil }

            let statsKey = item.kpId > 0 ? "kp_\(item.kpId)" : item.rootMediaKey
            let translation = preferredTranslation(
                in: finalEpisode.translations,
                preferredVoiceover: savedVoiceover,
                mediaKey: statsKey,
                fallbackMediaKey: item.rootMediaKey
            )

            guard let translation else { return nil }

            store.saveLastPlayed(mediaKey: item.rootMediaKey, season: finalSeason.season, episode: finalEpisode.episode)
            store.saveLastVoiceover(mediaKey: item.rootMediaKey, source: sourceKey, voiceover: translation.name, recordAffinity: false)
            store.saveLastStreamSource(mediaKey: item.rootMediaKey, source: source)
            if item.kpId > 0 {
                store.saveLastPlayed(kpId: item.kpId, season: finalSeason.season, episode: finalEpisode.episode)
                store.saveLastVoiceover(kpId: item.kpId, source: sourceKey, voiceover: translation.name, recordAffinity: false)
                store.saveLastStreamSource(mediaKey: "kp_\(item.kpId)", source: source)
            }

            let subs = episodeSubtitles[EpisodeKey(season: finalSeason.season, episode: finalEpisode.episode)] ?? []

            return ContinuePlaybackRoute(
                iframeUrl: translation.iframeUrl.isEmpty ? nil : translation.iframeUrl,
                title: item.title,
                kpId: item.kpId,
                season: finalSeason.season,
                episode: finalEpisode.episode,
                voiceover: translation.name,
                streamUrl: (source == .source2 && translation.streamUrl?.isEmpty == false) ? translation.streamUrl : nil,
                voices: result.allTranslationNames,
                initialQuality: preferredQuality,
                seriesResult: result,
                mediaKey: item.rootMediaKey,
                tmdbId: item.tmdbId,
                posterUrl: item.posterUrl,
                backdropUrl: item.backdropUrl,
                logoUrl: item.logoUrl,
                streamSource: source,
                customHeaders: customHeaders,
                subtitles: subs,
                episodeSubtitles: episodeSubtitles
            )
        }

        let statsKey = item.kpId > 0 ? "kp_\(item.kpId)" : item.rootMediaKey
        guard let movie = result.movie else { return nil }
        guard let translation = preferredTranslation(
            in: movie.translations,
            preferredVoiceover: savedVoiceover,
            mediaKey: statsKey,
            fallbackMediaKey: item.rootMediaKey
        ) else {
            return nil
        }

        store.saveLastPlayed(mediaKey: item.rootMediaKey, season: nil, episode: nil)
        store.saveLastVoiceover(mediaKey: item.rootMediaKey, source: sourceKey, voiceover: translation.name, recordAffinity: false)
        store.saveLastStreamSource(mediaKey: item.rootMediaKey, source: source)
        if item.kpId > 0 {
            store.saveLastPlayed(kpId: item.kpId, season: nil, episode: nil)
            store.saveLastVoiceover(kpId: item.kpId, source: sourceKey, voiceover: translation.name, recordAffinity: false)
            store.saveLastStreamSource(mediaKey: "kp_\(item.kpId)", source: source)
        }

        return ContinuePlaybackRoute(
            iframeUrl: translation.iframeUrl.isEmpty ? nil : translation.iframeUrl,
            title: item.title,
            kpId: item.kpId,
            season: nil,
            episode: nil,
            voiceover: translation.name,
            streamUrl: (source == .source2 && translation.streamUrl?.isEmpty == false) ? translation.streamUrl : nil,
            voices: result.allTranslationNames,
            initialQuality: preferredQuality,
            seriesResult: result,
            mediaKey: item.rootMediaKey,
            tmdbId: item.tmdbId,
            posterUrl: item.posterUrl,
            backdropUrl: item.backdropUrl,
            logoUrl: item.logoUrl,
            streamSource: source,
            customHeaders: customHeaders,
            subtitles: movieSubtitles,
            episodeSubtitles: [:]
        )
    }

    func markAsWatched(_ item: ContinueWatchingItem) {
        store.markAsWatched(mediaId: item.record.mediaId)
        Task { await reload() }
    }

    func markCurrentEpisodeWatched(_ item: ContinueWatchingItem) {
        store.markAsWatched(mediaId: item.record.mediaId)
        Task { await reload() }
    }

    func markEntireSeriesWatched(_ item: ContinueWatchingItem) {
        store.markSeriesWatched(mediaKey: item.rootMediaKey, kpId: item.kpId > 0 ? item.kpId : nil, tmdbId: item.tmdbId)
        Task { await reload() }
    }

    func removeFromHistory(_ item: ContinueWatchingItem) {
        store.removeHistory(for: item.rootMediaKey, kpId: item.kpId > 0 ? item.kpId : nil, tmdbId: item.tmdbId)
        store.removeRecord(mediaId: item.record.mediaId)
        Task { await reload() }
    }

    private func preferredTranslation(in translations: [AllohaTranslation], preferredVoiceover: String?, mediaKey: String? = nil, fallbackMediaKey: String? = nil) -> AllohaTranslation? {
        var community = PlaybackAnalyticsService.shared.cachedCommunityPopularVoices(for: mediaKey)
        if community.isEmpty, let fallbackMediaKey, fallbackMediaKey != mediaKey {
            community = PlaybackAnalyticsService.shared.cachedCommunityPopularVoices(for: fallbackMediaKey)
        }
        return bestTranslation(in: translations, preferredName: preferredVoiceover, communityPopularVoices: community)
    }

    private func preferredQualityForResume() -> VideoQualityPreference? {
        let rawValue = UserDefaults.standard.string(forKey: "preferredVideoQuality") ?? VideoQualityPreference.ask.rawValue
        let preference = VideoQualityPreference(rawValue: rawValue) ?? .ask
        return preference == .ask ? .auto : preference
    }
}

private struct ContinuePlaybackRoute: Identifiable {
    let id = UUID()
    let iframeUrl: String?
    let title: String
    let kpId: Int
    let season: Int?
    let episode: Int?
    let voiceover: String?
    let streamUrl: String?
    let voices: [String]
    let initialQuality: VideoQualityPreference?
    let seriesResult: AllohaApiResult?
    let mediaKey: String
    let tmdbId: Int?
    let posterUrl: String?
    let backdropUrl: String?
    let logoUrl: String?
    let streamSource: MediaStreamSource
    let customHeaders: [String: String]?
    let subtitles: [PlaybackSubtitle]
    let episodeSubtitles: [EpisodeKey: [PlaybackSubtitle]]
}

private struct ContinuePresentation: Identifiable {
    let id: Int // kpId
    var isReady: Bool = false
    var title: String
    var route: ContinuePlaybackRoute?
}

private struct ContinueWatchingCard: View, Equatable {
    let id: String
    let title: String
    let subtitle: String?
    let imageURL: URL?
    let logoURL: URL?
    let isNextEpisode: Bool
    let progressFraction: Double
    let progressText: String
    let remainingText: String?

    init(item: ContinueWatchingItem) {
        self.id = item.id
        self.title = item.title
        self.subtitle = item.subtitle
        self.imageURL = item.imageURL
        self.logoURL = item.logoUrl.flatMap { URL(string: $0) }
        self.isNextEpisode = item.isNextEpisode
        self.progressFraction = item.progressFraction
        self.progressText = item.progressText
        self.remainingText = item.remainingText
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.clear
            VStack(alignment: .leading, spacing: 12) {
                Spacer(minLength: 0)

                // Бейдж «Следующая серия»
                if isNextEpisode {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 9, weight: .bold))
                        Text("Следующая серия")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.white, in: Capsule())
                }

                HStack(alignment: .bottom, spacing: 10) {
                    if let logoURL {
                        AsyncCachedImage(url: logoURL) {
                            Color.clear
                                .frame(width: 120, height: 32, alignment: .leading)
                        } content: { image in
                            Image(uiImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: 180, maxHeight: 42, alignment: .leading)
                                .shadow(color: .black.opacity(0.4), radius: 4, x: 0, y: 2)
                        } fallback: {
                            titleTextView
                        }
                    } else {
                        titleTextView
                    }

                    Spacer(minLength: 8)

                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                            .blendMode(.plusLighter)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                }

                if isNextEpisode {
                    // Для следующей серии прогресс-бар не показываем
                    EmptyView()
                } else {
                    ContinueProgressBar(progress: progressFraction)

                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(progressText)
                            .font(.system(size: 12.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.92))
                            .blendMode(.plusLighter)

                        Spacer(minLength: 0)

                        if let remainingText {
                            Text(remainingText)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.70))
                                .blendMode(.plusLighter)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 190)
        .background {
            ContinueArtworkView(url: imageURL)
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 18, x: 0, y: 8)
    }

    private var titleTextView: some View {
        Text(title)
            .font(.system(size: 20, weight: .bold))
            .foregroundStyle(.white)
            .blendMode(.plusLighter)
            .lineLimit(2)
    }
}

private struct ContinueArtworkView: View {
    let url: URL?

    private var shade: some View {
        LinearGradient(
            colors: [
                .black.opacity(0.10),
                .black.opacity(0.28),
                .black.opacity(0.88)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    var body: some View {
        AsyncCachedImage(
            url: url,
            maxPixelSize: 960,
            revealStyle: .vignetteMaterialize(cornerRadius: 24)
        ) {
            PosterShimmerPlaceholder(cornerRadius: 24, seed: url?.absoluteString)
                .overlay { PosterLoadingCaptionShade(cornerRadius: 24) }
        } content: { image in
            // Keep the reveal and gradient aligned to the card for portrait sources too.
            Color.clear
                .overlay { Image(uiImage: image).resizable().scaledToFill() }
                .clipped()
                .overlay(shade)
        } fallback: {
            ContinueArtworkPlaceholder()
                .background(Color(UIColor.secondarySystemFill))
                .overlay(shade)
        }
    }
}

private struct ContinueArtworkPlaceholder: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(UIColor.secondarySystemFill),
                    Color(UIColor.tertiarySystemFill)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Image(systemName: "play.rectangle.on.rectangle.fill")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }
}

private struct ContinueProgressBar: View {
    let progress: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.20))

                Capsule()
                    .fill(.white)
                    .frame(width: geometry.size.width * max(0, min(progress, 1)))
            }
        }
        .frame(height: 4.5)
        .blendMode(.plusLighter)
    }
}

private struct ContinueEmptyState: View {
    var body: some View {
        AppEmptyStateView(
            icon: "clock.arrow.circlepath",
            title: "Пока нечего продолжать",
            description: "Фильмы и серии, которые ты уже начал смотреть, появятся здесь с прогрессом и временем."
        )
    }
}

private enum ContinueTimeFormatter {
    static func playback(_ seconds: Double) -> String {
        let clamped = max(Int(seconds.rounded()), 0)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }

        return String(format: "%d:%02d", minutes, secs)
    }

    static func shortDuration(_ seconds: Double) -> String {
        let clamped = max(Int(seconds.rounded()), 0)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60

        if hours > 0 {
            return minutes > 0 ? "\(hours) ч \(minutes) мин" : "\(hours) ч"
        }

        if minutes > 0 {
            return "\(minutes) мин"
        }

        return "\(max(clamped, 1)) сек"
    }
}
