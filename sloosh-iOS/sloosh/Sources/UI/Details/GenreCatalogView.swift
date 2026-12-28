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

    private var displayTitle: String {
        if let discoveryCategory { return discoveryCategory.title }
        let lower = genre.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "нф и фэнтези" || lower == "научная фантастика и фэнтези" {
            return "НФ и фэнтези"
        }
        return genre.capitalized
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if viewModel.isLoading && viewModel.items.isEmpty {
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
                            Task { await viewModel.loadInitial(force: true) }
                        }
                        .padding(.top, 60)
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
                }
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .refreshable {
            await viewModel.loadInitial(force: true)
        }
        .autoRetryOnReconnect(when: viewModel.items.isEmpty && !viewModel.isLoading) {
            await viewModel.loadInitial(force: true)
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if let discoveryCategory, !dynamicTypeSize.isAccessibilitySize {
                    GenreWordmark(category: discoveryCategory, width: 128, height: 30)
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
    @Published var canLoadMore = true
    @Published var directPlaybackMovie: MediaDto? = nil
    @Published var playerConfig: PlayerConfig? = nil

    private var page = 1

    init(genre: String, mediaType: String? = nil, discoveryCategory: CatalogGenreDiscovery? = nil) {
        self.genre = genre
        self.mediaType = mediaType
        self.discoveryCategory = discoveryCategory
    }

    private var filters: SearchFilters {
        discoveryCategory?.filters ?? SearchFilters(type: mediaType, genres: genre)
    }

    func loadInitial(force: Bool = false) async {
        guard !isLoading else { return }
        isLoading = true
        hasError = false
        defer { isLoading = false }

        do {
            let response = try await MoviesRepository.shared.searchMoviesResponse(query: "", page: 1, filters: filters)
            let raw = response.results ?? []
            let valid = filterValidItems(raw)
            if !valid.isEmpty || items.isEmpty {
                items = valid
            }
            page = 1
            canLoadMore = !raw.isEmpty
            hasError = false
        } catch {
            if items.isEmpty {
                hasError = true
            }
            print("Failed to load genre catalog: \(error)")
        }
    }

    func loadNextPage() async {
        guard !isLoading, !isAppending, canLoadMore else { return }
        isAppending = true
        defer { isAppending = false }

        let nextPage = page + 1
        do {
            let response = try await MoviesRepository.shared.searchMoviesResponse(query: "", page: nextPage, filters: filters)
            let raw = response.results ?? []
            if raw.isEmpty {
                canLoadMore = false
                return
            }
            let valid = filterValidItems(raw)
            var existing = Set(items.map(\.artworkIdentifier))
            let unique = valid.filter { existing.insert($0.artworkIdentifier).inserted }
            items.append(contentsOf: unique)
            page = nextPage
        } catch {
            print("Failed to load next page of genre catalog: \(error)")
        }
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
