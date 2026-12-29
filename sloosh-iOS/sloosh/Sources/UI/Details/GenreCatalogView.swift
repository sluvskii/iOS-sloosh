import SwiftUI

struct GenreCatalogView: View {
    let genre: String
    let mediaType: String?
    private let discoveryCategory: CatalogGenreDiscovery?
    @StateObject private var viewModel: GenreCatalogViewModel
    @ObservedObject private var networkMonitor = NetworkMonitor.shared
    @State private var pendingPlayerConfig: PlayerConfig? = nil
    @Namespace private var navigationTransition
    @AppStorage("cardDensity") private var cardDensity: CardDensity = .regular
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var scrollOffset: CGFloat = 0

    init(genre: String, mediaType: String? = nil) {
        self.genre = genre
        self.mediaType = mediaType
        self.discoveryCategory = nil
        _viewModel = StateObject(wrappedValue: GenreCatalogViewModel(genre: genre, mediaType: mediaType))
    }

    init(category: CatalogGenreDiscovery) {
        self.genre = category.title
        self.mediaType = nil
        self.discoveryCategory = category
        _viewModel = StateObject(wrappedValue: GenreCatalogViewModel(genre: category.title, discoveryCategory: category))
    }

    private var columns: [GridItem] {
        let spacing: CGFloat = cardDensity == .compact ? 8 : 16
        let minWidth: CGFloat = cardDensity == .compact ? 95 : 105
        return [GridItem(.adaptive(minimum: minWidth), spacing: spacing)]
    }

    /// Display artwork is independent of the legacy route and its media type.
    private var wordmarkCategory: CatalogGenreDiscovery? {
        discoveryCategory ?? CatalogGenreDiscovery.wordmark(for: genre)
    }

    private var displayTitle: String {
        discoveryCategory?.title ?? CatalogGenreDiscovery.presentationTitle(for: genre)
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if (viewModel.isLoading || viewModel.isAppending) && viewModel.items.isEmpty {
                    let spacing: CGFloat = cardDensity == .compact ? 8 : 16
                    let padding: CGFloat = cardDensity == .compact ? 12 : 16
                    LazyVGrid(columns: columns, spacing: spacing) {
                        ForEach(0..<9, id: \.self) { _ in
                            MoviePosterCardPlaceholder()
                        }
                    }
                    .padding(padding)
                } else if viewModel.items.isEmpty {
                    if !networkMonitor.isConnected || viewModel.hasError {
                        AppEmptyStateView.networkError {
                            Task { await viewModel.retryLoad() }
                        }
                        .padding(.top, 60)
                    } else if viewModel.canLoadMore {
                        AppEmptyStateView(
                            icon: "film",
                            title: "Продолжить загрузку",
                            description: "На следующих страницах могут быть другие результаты"
                        )
                        .padding(.top, 60)
                        continuationButton
                    } else {
                        AppEmptyStateView(
                            icon: "film",
                            title: "Ничего не найдено",
                            description: "В категории «\(displayTitle)» пока нет доступных фильмов"
                        )
                        .padding(.top, 60)
                    }
                } else {
                    let spacing: CGFloat = cardDensity == .compact ? 8 : 16
                    let padding: CGFloat = cardDensity == .compact ? 12 : 16
                    LazyVGrid(columns: columns, spacing: spacing) {
                        ForEach(viewModel.items, id: \.artworkIdentifier) { movie in
                            MovieDetailsNavigationLink(movie: movie, navigationTransition: navigationTransition)
                                .contextMenu {
                                    Group {
                                        Button {
                                            viewModel.directPlaybackMovie = movie
                                        } label: {
                                            Label("Смотреть", systemImage: "play.fill")
                                        }
                                        
                                        NavigationLink(destination: DetailsView(movieId: movie.id, mediaType: movie.type, navigationTransitionID: nil, navigationTransitionNamespace: nil)) {
                                            Label("Подробнее", systemImage: "info.circle")
                                        }
                                    }
                                    .tint(nil)
                                }
                                .onAppear {
                                    if movie.artworkIdentifier == viewModel.items.last?.artworkIdentifier {
                                        Task {
                                            await viewModel.loadNextPage()
                                        }
                                    }
                                }
                        }

                        if viewModel.isAppending {
                            ForEach(0..<3, id: \.self) { _ in
                                MoviePosterCardPlaceholder()
                            }
                        }
                    }
                    .padding(padding)
                    if viewModel.needsContinuation && !viewModel.isLoading && !viewModel.isAppending {
                        continuationButton
                    }
                }
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .refreshable {
            await viewModel.loadInitial(force: true)
        }
        .autoRetryOnReconnect(when: viewModel.items.isEmpty && !viewModel.isLoading && !viewModel.isAppending) {
            await viewModel.retryLoad()
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if let wordmarkCategory, !dynamicTypeSize.isAccessibilitySize {
                    GenreWordmark(category: wordmarkCategory, width: 128, height: 30)
                        .accessibilityAddTraits(.isHeader)
                } else {
                    ToolbarScreenTitle(displayTitle)
                }
            }
        }
        .fullWidthSwipeBack()
        .sheet(item: $viewModel.directPlaybackMovie, onDismiss: {
            if let pending = pendingPlayerConfig {
                pendingPlayerConfig = nil
                DispatchQueue.main.async {
                    viewModel.playerConfig = pending
                }
            }
        }) { movie in
            HomeDirectPlayWrapper(
                movieId: movie.id,
                fallbackTitle: movie.title ?? movie.name ?? movie.originalTitle ?? "",
                initialKpId: movie.externalIds?.kp
            ) { config in
                pendingPlayerConfig = config
                viewModel.directPlaybackMovie = nil
            }
        }
        .fullScreenCover(item: $viewModel.playerConfig, onDismiss: {
            viewModel.playerConfig = nil
        }) { config in
            PlayerView(config: config)
                .preferredColorScheme(.dark)
                .environment(\.colorScheme, .dark)
        }
        .task {
            if viewModel.items.isEmpty {
                await viewModel.loadInitial()
            }
        }
    }

    private var continuationButton: some View {
        Button {
            Task { await viewModel.retryLoad() }
        } label: {
            Text(viewModel.hasError ? "Повторить загрузку" : "Продолжить загрузку")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .glassForeground()
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .glassEffect(.regular.interactive(), in: Capsule())
        }
        .buttonStyle(.glassPress)
        .padding(.vertical, 16)
    }
}

@MainActor
class GenreCatalogViewModel: ObservableObject {
    let genre: String
    let mediaType: String?
    private let discoveryCategory: CatalogGenreDiscovery?
    @Published var items: [MediaDto] = []
    @Published var isLoading = false
    @Published var isAppending = false
    @Published var hasError = false
    @Published private(set) var canLoadMore = false
    @Published private(set) var needsContinuation = false
    @Published var directPlaybackMovie: MediaDto? = nil
    @Published var playerConfig: PlayerConfig? = nil

    private var page = 0
    private var nextCursor: String?
    // Match the existing SearchViewModel window and page limit.
    private let scanLimit = 2
    private let pageLimit = 500

    init(genre: String, mediaType: String? = nil, discoveryCategory: CatalogGenreDiscovery? = nil) {
        self.genre = genre
        self.mediaType = mediaType
        self.discoveryCategory = discoveryCategory
    }

    private var filters: SearchFilters {
        discoveryCategory?.filters ?? SearchFilters(type: mediaType, genres: genre)
    }

    func loadInitial(force: Bool = false) async {
        guard !isLoading, !isAppending else { return }
        isLoading = true
        hasError = false
        defer { isLoading = false }

        do {
            try await loadPageWindow(startPage: 1, cursor: nil, replacing: true)
        } catch {
            if !Task.isCancelled && items.isEmpty {
                hasError = true
            }
            print("Failed to load genre catalog: \(error)")
        }
    }

    func retryLoad() async {
        if page > 0 && canLoadMore && needsContinuation {
            await loadNextPage()
        } else {
            await loadInitial(force: true)
        }
    }

    func loadNextPage() async {
        guard !isLoading, !isAppending, canLoadMore else { return }
        isAppending = true
        hasError = false
        defer { isAppending = false }

        do {
            try await loadPageWindow(startPage: page + 1, cursor: nextCursor, replacing: false)
        } catch {
            if !Task.isCancelled {
                hasError = true
                needsContinuation = true
            }
            print("Failed to load next page of genre catalog: \(error)")
        }
    }

    private func loadPageWindow(startPage: Int, cursor: String?, replacing: Bool) async throws {
        var requestPage = startPage
        var requestCursor = cursor
        var existing = Set(replacing ? [] : items.map(\.artworkIdentifier))
        var additions: [MediaDto] = []
        var more = false
        for index in 0..<scanLimit {
            let response = try await MoviesRepository.shared.searchMoviesResponse(
                query: "", page: requestPage, filters: filters, cursor: requestCursor
            )
            try Task.checkCancellation()
            additions.append(contentsOf: filterValidItems(response.allItems).filter {
                existing.insert($0.artworkIdentifier).inserted
            })
            requestCursor = response.nextCursor
            more = requestPage < pageLimit && (requestCursor != nil || requestPage < response.effectiveTotalPages)
            // Post-filtered or duplicate-only pages may be followed by usable results.
            // Never scan indefinitely, and do not request the next page on failure.
            if !additions.isEmpty || !more || index + 1 == scanLimit { break }
            requestPage += 1
        }
        // Commit the bounded window atomically. Failed/cancelled requests keep the
        // displayed items and exact page/cursor, so retry repeats the same window.
        items = replacing ? additions : items + additions
        page = requestPage
        nextCursor = requestCursor
        canLoadMore = more
        needsContinuation = more && additions.isEmpty
        hasError = false
    }

    private func filterValidItems(_ items: [MediaDto]) -> [MediaDto] {
        return items.filter { item in
            guard discoveryCategory?.accepts(item) != false else { return false }
            let poster = item.poster ?? item.posterUrl ?? item.poster_path ?? ""
            let hasPoster = !poster.isEmpty && !poster.lowercased().contains("no-poster")
            let hasTitle = !(item.title ?? item.name ?? "").isEmpty
            return hasPoster && hasTitle
        }
    }
}
