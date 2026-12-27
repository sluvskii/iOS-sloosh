import SwiftUI
import UIKit
import Combine

private enum SearchScreenState: Equatable {
    case discovery
    case skeleton
    case error
    case empty
    case results
}

struct SearchView: View {
    @StateObject private var viewModel = SearchViewModel(
        historyScope: AuthRepository.shared.currentUser?.id ?? "guest",
        cursorLoader: { query, page, filters, cursor in
            try await MoviesRepository.shared.searchMoviesResponse(query: query, page: page, filters: filters, cursor: cursor)
        },
        suggestionsLoader: { query in try await MoviesApi.shared.searchSuggestions(query: query) },
        diagnostic: { AppDiagnostics.shared.log($0) },
        loadPage: { query, page, filters in
            try await MoviesRepository.shared.searchMoviesResponse(query: query, page: page, filters: filters)
        }
    )
    @ObservedObject private var mediaOverrides = MediaOverridesRepository.shared
    @State private var pendingPlayerConfig: PlayerConfig? = nil
    @State private var showFilters = false
    @State private var isSearchPresented = false
    @State private var scrollOffset: CGFloat = 0
    @State private var studioBrands = StudioBrand.all
    @Namespace private var navigationTransition
    @AppStorage("cardDensity") private var cardDensity: CardDensity = .regular

    private enum SearchSheetDestination: Identifiable {
        case filters
        case directPlay(MediaDto)

        var id: String {
            switch self {
            case .filters: return "filters"
            case .directPlay(let movie): return "directPlay_\(movie.id)"
            }
        }
    }

    private var activeSearchSheet: Binding<SearchSheetDestination?> {
        Binding(
            get: {
                if let movie = viewModel.directPlaybackMovie {
                    return .directPlay(movie)
                }
                if showFilters {
                    return .filters
                }
                return nil
            },
            set: { newValue in
                switch newValue {
                case .filters:
                    viewModel.directPlaybackMovie = nil
                    showFilters = true
                case .directPlay(let movie):
                    showFilters = false
                    viewModel.directPlaybackMovie = movie
                case .none:
                    showFilters = false
                    viewModel.directPlaybackMovie = nil
                }
            }
        )
    }

    private var hasSearchContextChrome: Bool {
        !viewModel.isDiscovery && (!viewModel.searchFilters.isEmpty || viewModel.resolvedQuery != nil)
    }

    private var topBlurOpacity: Double {
        min(1.0, Double(max(0, scrollOffset) / 28.0))
    }

    private var columns: [GridItem] {
        let spacing: CGFloat = cardDensity == .compact ? 8 : 16
        let minWidth: CGFloat = cardDensity == .compact ? 95 : 105
        return [GridItem(.adaptive(minimum: minWidth), spacing: spacing)]
    }

    private var screenState: SearchScreenState {
        if viewModel.isDiscovery { return .discovery }
        if viewModel.isLoading && viewModel.results.isEmpty { return .skeleton }
        if viewModel.error != nil && viewModel.results.isEmpty { return .error }
        if viewModel.results.isEmpty { return .empty }
        return .results
    }

    var body: some View {
        NavigationStack {
            ZStack {
                switch screenState {
                case .discovery:
                    SearchDiscoveryView(
                        viewModel: viewModel,
                        studioBrands: studioBrands,
                        navigationTransition: navigationTransition,
                        scrollOffset: $scrollOffset
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.99)))

                case .skeleton:
                    skeletonGrid
                        .transition(.opacity)

                case .error:
                    errorView
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))

                case .empty:
                    emptyView
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))

                case .results:
                    resultsGrid
                        .transition(.opacity)
                }
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.88), value: screenState)
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: viewModel.searchFilters)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $viewModel.searchQuery, isPresented: $isSearchPresented, prompt: "Фильмы и сериалы")
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .onSubmit(of: .search) {
                isSearchPresented = false
                Task { await viewModel.submit() }
            }
            .navigationDestination(item: $viewModel.suggestionDestination) { destination in
                DetailsView(movieId: destination.movieId, mediaType: destination.mediaType, navigationTransitionID: nil, navigationTransitionNamespace: nil)
            }
            .safeAreaBar(edge: .top, spacing: 0) { searchContext }
            .task {
                let brands = StudioBrand.fromCategories(await MoviesRepository.shared.getCategories())
                if !brands.isEmpty { studioBrands = brands }
                await loadDiscoveryIfNeeded()
            }
            .autoRetryOnReconnect(when: viewModel.error != nil || viewModel.discoveryMovies.isEmpty) {
                if viewModel.error != nil {
                    await viewModel.retry()
                }
                await loadDiscoveryIfNeeded()
            }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    ToolbarScreenTitle("Поиск")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 10) {
                        if viewModel.isLoading && !viewModel.results.isEmpty {
                            ProgressView()
                                .controlSize(.small)
                                .transition(.scale.combined(with: .opacity))
                        }

                        Button {
                            showFilters = true
                        } label: {
                            let hasFilters = !viewModel.searchFilters.isEmpty
                            Image(systemName: hasFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(hasFilters ? Color.slooshAccent : Color.primary)
                                .glassForeground(isEnabled: GlassForegroundAppearance.shouldBlend(tint: hasFilters ? Color.slooshAccent : .primary))
                        }
                        .tint(!viewModel.searchFilters.isEmpty ? Color.slooshAccent : .primary)
                        .accessibilityLabel("Фильтры")
                    }
                    .animation(.easeInOut(duration: 0.2), value: viewModel.isLoading)
                }
            }
            .sheet(item: activeSearchSheet, onDismiss: {
                if let pending = pendingPlayerConfig {
                    pendingPlayerConfig = nil
                    DispatchQueue.main.async {
                        viewModel.playerConfig = pending
                    }
                }
            }) { sheet in
                switch sheet {
                case .filters:
                    SearchFilterSheet(filters: $viewModel.searchFilters, context: .search)
                case .directPlay(let movie):
                    HomeDirectPlayWrapper(
                        movieId: movie.id,
                        fallbackTitle: movie.title ?? movie.name ?? movie.originalTitle ?? "",
                        initialKpId: movie.externalIds?.kp
                    ) { config in
                        pendingPlayerConfig = config
                        viewModel.directPlaybackMovie = nil
                    }
                }
            }
            .fullScreenCover(item: $viewModel.playerConfig, onDismiss: {
                viewModel.playerConfig = nil
            }) { config in
                PlayerView(config: config)
                    .preferredColorScheme(.dark)
                    .environment(\.colorScheme, .dark)
            }
        }
    }

    // MARK: - Substates

    private var skeletonGrid: some View {
        ScrollView(showsIndicators: false) {
            let spacing: CGFloat = cardDensity == .compact ? 8 : 16
            let padding: CGFloat = cardDensity == .compact ? 12 : 16
            LazyVGrid(columns: columns, spacing: spacing) {
                ForEach(0..<12, id: \.self) { _ in
                    MoviePosterCardPlaceholder()
                }
            }
            .padding(padding)
        }
        .scrollDisabled(true)
        .scrollEdgeEffectStyle(.soft, for: .all)
    }

    private var resultsGrid: some View {
        ScrollView {
            let spacing: CGFloat = cardDensity == .compact ? 8 : 16
            let padding: CGFloat = cardDensity == .compact ? 12 : 16
            LazyVGrid(columns: columns, spacing: spacing) {
                ForEach(Array(viewModel.results.enumerated()), id: \.element.artworkIdentifier) { index, movie in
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
                        .simultaneousGesture(TapGesture().onEnded { viewModel.rememberCurrentQuery() })
                        .onAppear {
                            let threshold = max(0, viewModel.results.count - 4)
                            if index >= threshold {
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
            .opacity(viewModel.isLoading ? 0.65 : 1.0)
            .animation(.easeInOut(duration: 0.18), value: viewModel.isLoading)

            paginationFooter
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top
        } action: { _, newOffset in
            scrollOffset = newOffset
        }
        .refreshable {
            await viewModel.performSearch(reset: true, preserveResults: true)
        }
    }

    @ViewBuilder
    private var errorView: some View {
        if viewModel.isInvalidRequest {
            AppEmptyStateView(
                icon: "line.3.horizontal.decrease.circle",
                title: "Некорректные фильтры",
                description: viewModel.error ?? "Проверьте параметры фильтра и попробуйте снова.",
                action: .init(label: "Изменить фильтры", style: .glass) { showFilters = true }
            )
        } else {
            AppEmptyStateView.networkError(message: viewModel.error) {
                Task { await viewModel.retry() }
            }
        }
    }

    private func loadDiscoveryIfNeeded() async {
        guard viewModel.discoveryMovies.isEmpty else { return }
        viewModel.setDiscoveryLoading(true)
        if let trending = try? await MoviesRepository.shared.getTrending(page: 1), !trending.isEmpty {
            viewModel.setDiscoveryMovies(trending)
        } else if let popular = try? await MoviesRepository.shared.getPopularMovies(page: 1) {
            viewModel.setDiscoveryMovies(popular)
        } else {
            viewModel.setDiscoveryLoading(false)
        }
    }

    private var emptyView: some View {
        AppEmptyStateView(
            icon: "magnifyingglass",
            title: "Ничего не найдено",
            description: viewModel.searchFilters.isEmpty
                ? "Проверьте написание названия или попробуйте другое слово"
                : "Попробуйте изменить или сбросить выбранные фильтры",
            action: viewModel.searchFilters.isEmpty
                ? nil
                : .init(label: "Сбросить фильтры", style: .glass) {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        viewModel.searchFilters = SearchFilters()
                    }
                }
        )
    }

    @ViewBuilder
    private var searchContext: some View {
        let hasFilters = !viewModel.searchFilters.isEmpty
        let hasCorrection = viewModel.resolvedQuery != nil
        if !viewModel.isDiscovery && (hasFilters || hasCorrection) {
            VStack(alignment: .leading, spacing: 2) {
                if hasFilters {
                    ActiveSearchFiltersStrip(searchFilters: $viewModel.searchFilters)
                }

                if let resolved = viewModel.resolvedQuery {
                    Text("Показано для «\(resolved)»")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.top, hasFilters ? 0 : 4)
                        .accessibilityLabel("Уточнённый запрос: \(resolved)")
                }
            }
            .padding(.top, 2)
            .padding(.bottom, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var paginationFooter: some View {
        if let error = viewModel.error {
            VStack(spacing: 10) {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    Task { await viewModel.retry() }
                } label: {
                    Text("Повторить загрузку")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .glassForeground()
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .glassEffect(.regular.interactive(), in: Capsule())
                }
                .buttonStyle(.glassPress)
            }
            .padding(.top, 8)
        } else if viewModel.hasMore && !viewModel.isAppending {
            Button {
                Task { await viewModel.loadNextPage() }
            } label: {
                Text("Показать ещё")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .glassForeground()
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .glassEffect(.regular.interactive(), in: Capsule())
            }
            .buttonStyle(.glassPress)
            .padding(.top, 6)
        }
    }
}

// MARK: - Discovery Showcase

struct SearchDiscoveryView: View {
    @ObservedObject var viewModel: SearchViewModel
    let studioBrands: [StudioBrand]
    let navigationTransition: Namespace.ID
    @Binding var scrollOffset: CGFloat

    private struct GenreTile: Identifiable {
        let name: String
        let icon: String
        var id: String { name }
    }

    private let genreTiles: [GenreTile] = [
        GenreTile(name: "Боевик", icon: "bolt.fill"),
        GenreTile(name: "Комедия", icon: "face.smiling.fill"),
        GenreTile(name: "Драма", icon: "theatermasks.fill"),
        GenreTile(name: "Фантастика", icon: "sparkles"),
        GenreTile(name: "Триллер", icon: "eye.fill"),
        GenreTile(name: "Ужасы", icon: "moon.stars.fill"),
        GenreTile(name: "Детектив", icon: "magnifyingglass"),
        GenreTile(name: "Мелодрама", icon: "heart.fill"),
        GenreTile(name: "Приключения", icon: "map.fill"),
        GenreTile(name: "Фэнтези", icon: "wand.and.stars"),
        GenreTile(name: "Мультфильм", icon: "paintpalette.fill"),
        GenreTile(name: "Криминал", icon: "flame.fill"),
        GenreTile(name: "Семейный", icon: "figure.2.and.child.holdinghands"),
        GenreTile(name: "Аниме", icon: "star.fill")
    ]

    private let tileColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                // 1. Recent queries (single horizontal row, never a wall of pills)
                if !viewModel.history.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Недавние")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.primary)
                            Spacer()
                            Button("Очистить") {
                                SlooshHaptics.destructive()
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                                    viewModel.clearHistory()
                                }
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.slooshAccent)
                        }
                        .padding(.horizontal, 16)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(viewModel.history, id: \.self) { query in
                                    HStack(spacing: 7) {
                                        Button {
                                            viewModel.selectHistory(query)
                                        } label: {
                                            HStack(spacing: 6) {
                                                Image(systemName: "clock")
                                                    .font(.system(size: 12, weight: .semibold))
                                                    .foregroundStyle(.secondary)
                                                Text(query)
                                                    .font(.system(size: 14, weight: .medium))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        .buttonStyle(.glassPress)

                                        Button {
                                            withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                                                viewModel.removeHistory(query)
                                            }
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 10, weight: .bold))
                                                .foregroundStyle(.secondary)
                                                .padding(2)
                                        }
                                        .buttonStyle(.glassPress)
                                        .accessibilityLabel("Удалить запрос «\(query)» из истории")
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .contentShape(Capsule())
                                    .glassEffect(.regular.interactive(), in: Capsule())
                                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                        }
                        .scrollClipDisabled()
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                // 2. Trending Cinema Carousel
                if viewModel.isDiscoveryLoading || !viewModel.discoveryMovies.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Сейчас в тренде")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 16)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: 12) {
                                if viewModel.discoveryMovies.isEmpty {
                                    ForEach(0..<5, id: \.self) { _ in
                                        MoviePosterCardPlaceholder()
                                            .frame(width: 122)
                                    }
                                } else {
                                    ForEach(viewModel.discoveryMovies.prefix(15), id: \.artworkIdentifier) { movie in
                                        MovieDetailsNavigationLink(movie: movie, navigationTransition: navigationTransition)
                                            .frame(width: 122)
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
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 4)
                        }
                        .scrollClipDisabled()
                    }
                }

                // 3. Genres 2-Column Cinema Tiles
                VStack(alignment: .leading, spacing: 8) {
                    Text("Жанры")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 16)

                    LazyVGrid(columns: tileColumns, spacing: 10) {
                        ForEach(genreTiles) { tile in
                            NavigationLink(destination: GenreCatalogView(genre: tile.name)) {
                                HStack(spacing: 8) {
                                    Image(systemName: tile.icon)
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(Color.slooshAccent)
                                        .frame(width: 28, height: 28)
                                        .background(Color.slooshAccent.opacity(0.14), in: Circle())

                                    Text(tile.name)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.84)
                                        .allowsTightening(true)

                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.glassPress)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                }

                // 4. Both types are immediately discoverable; the existing
                // catalog routes remain unchanged and each rail loads lazily.
                StudioBrandRail(title: "Студии", brands: studioBrands.filter { !$0.isNetwork })
                StudioBrandRail(title: "Стриминги", brands: studioBrands.filter { $0.isNetwork })
            }
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .refreshable {
            if let trending = try? await MoviesRepository.shared.getTrending(page: 1, force: true), !trending.isEmpty {
                viewModel.setDiscoveryMovies(trending)
            } else if let popular = try? await MoviesRepository.shared.getPopularMovies(page: 1, force: true), !popular.isEmpty {
                viewModel.setDiscoveryMovies(popular)
            }
        }
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top
        } action: { _, newOffset in
            scrollOffset = newOffset
        }
    }
}


/// Horizontal wordmark tiles with equal bounds, not variable-width text pills.
private struct StudioBrandRail: View {
    let title: String
    let brands: [StudioBrand]
    @ScaledMetric(relativeTo: .subheadline) private var tileWidth: CGFloat = 156
    @ScaledMetric(relativeTo: .subheadline) private var logoHeight: CGFloat = 38

    var body: some View {
        if !brands.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 16)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        ForEach(brands) { brand in
                            NavigationLink(destination: StudioCatalogView(brand: brand)) {
                                StudioBrandWordmark(
                                    brand: brand,
                                    title: brand.name,
                                    width: min(tileWidth, 220) - 24,
                                    height: min(logoHeight, 80)
                                )
                                .padding(.horizontal, 12)
                                .padding(.vertical, 14)
                                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.glassPress)
                            .accessibilityLabel(Text(brand.name))
                            .accessibilityHint(Text(brand.isNetwork ? "Открыть каталог платформы" : "Открыть каталог студии"))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                }
                .scrollClipDisabled()
            }
        }
    }
}
