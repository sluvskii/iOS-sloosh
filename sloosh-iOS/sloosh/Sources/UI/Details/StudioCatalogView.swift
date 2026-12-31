import SwiftUI
import UIKit

@MainActor
final class StudioCatalogViewModel: ObservableObject {
    let studioId: String
    let studioName: String
    
    @Published var items: [MediaDto] = []
    @Published var isLoading = false
    @Published var isAppending = false
    @Published var hasError = false
    @Published var currentPage = 1
    @Published var totalPages = 1
    @Published private(set) var needsContinuation = false
    private let scanLimit = 2
    private let pageLimit = 500

    var canLoadMore: Bool { currentPage < min(totalPages, pageLimit) }
    @Published var directPlaybackMovie: MediaDto? = nil
    @Published var playerConfig: PlayerConfig? = nil
    
    init(studioId: String, studioName: String) {
        self.studioId = studioId
        self.studioName = studioName
        if let cached = MoviesRepository.shared.getCachedCollection(id: studioId, page: 1) {
            self.items = uniqueItems(cached.items)
            self.totalPages = cached.totalPages
        }
        Task {
            await loadInitial(force: false)
        }
    }
    
    func loadInitial(force: Bool = false) async {
        guard !isLoading, !isAppending else { return }
        isLoading = true
        hasError = false
        defer { isLoading = false }
        
        do {
            try await loadPageWindow(startPage: 1, replacing: true, force: force)
        } catch {
            if !Task.isCancelled && items.isEmpty {
                hasError = true
            }
        }
    }

    func retryLoad() async {
        if needsContinuation && canLoadMore {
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
            try await loadPageWindow(startPage: currentPage + 1, replacing: false)
        } catch {
            if !Task.isCancelled {
                hasError = true
                needsContinuation = true
            }
        }
    }

    private func loadPageWindow(startPage: Int, replacing: Bool, force: Bool = false) async throws {
        var requestPage = startPage
        var seen = Set(replacing ? [] : items.map(\.artworkIdentifier))
        var additions: [MediaDto] = []
        var lastTotalPages = 1
        for index in 0..<scanLimit {
            let result = try await MoviesRepository.shared.getCollection(id: studioId, page: requestPage, force: force)
            try Task.checkCancellation()
            additions.append(contentsOf: result.items.filter { seen.insert($0.artworkIdentifier).inserted })
            lastTotalPages = result.totalPages
            if !additions.isEmpty || requestPage >= min(lastTotalPages, pageLimit) || index + 1 == scanLimit { break }
            requestPage += 1
        }
        // Keep the existing page and items on failure/cancellation, even if a
        // previous page in the bounded window contained only duplicates.
        items = replacing ? additions : items + additions
        currentPage = requestPage
        totalPages = lastTotalPages
        needsContinuation = canLoadMore && additions.isEmpty
        hasError = false
    }

    private func uniqueItems(_ candidates: [MediaDto], excluding existing: [MediaDto] = []) -> [MediaDto] {
        var seen = Set(existing.map(\.artworkIdentifier))
        return candidates.filter { seen.insert($0.artworkIdentifier).inserted }
    }
}

struct StudioCatalogView: View {
    let studioId: String
    let studioName: String
    let brand: StudioBrand
    @StateObject private var viewModel: StudioCatalogViewModel
    @ObservedObject private var networkMonitor = NetworkMonitor.shared
    @State private var pendingPlayerConfig: PlayerConfig? = nil
    @Namespace private var navigationTransition
    @AppStorage("cardDensity") private var cardDensity: CardDensity = .regular
    @Environment(\.dismiss) private var dismiss
    @State private var scrollOffset: CGFloat = 0

    init(brand: StudioBrand) {
        self.brand = brand
        self.studioId = brand.id
        self.studioName = brand.name
        _viewModel = StateObject(wrappedValue: StudioCatalogViewModel(studioId: brand.id, studioName: brand.name))
    }

    private var studioToolbarTitle: some View {
        StudioBrandArtwork(brand: brand, title: studioName, maxWidth: 172, maxHeight: 30)
        .frame(maxWidth: 172)
        .frame(height: 32)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(studioName)
        .accessibilityAddTraits(.isHeader)
    }

    private var columns: [GridItem] {
        let spacing: CGFloat = cardDensity == .compact ? 8 : 16
        let minWidth: CGFloat = cardDensity == .compact ? 95 : 105
        return [GridItem(.adaptive(minimum: minWidth), spacing: spacing)]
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
                            icon: "film.stack",
                            title: "Продолжить загрузку",
                            description: "На следующих страницах могут быть другие релизы"
                        )
                        .padding(.top, 60)
                        continuationButton
                    } else {
                        AppEmptyStateView(
                            icon: "film.stack",
                            title: "Ничего не найдено",
                            description: "В каталоге студии «\(studioName)» пока нет доступных релизов"
                        )
                        .padding(.top, 60)
                    }
                } else {
                    let spacing: CGFloat = cardDensity == .compact ? 8 : 16
                    let padding: CGFloat = cardDensity == .compact ? 12 : 16
                    LazyVGrid(columns: columns, spacing: spacing) {
                        ForEach(viewModel.items, id: \.artworkIdentifier) { movie in
                            MovieDetailsNavigationLink(movie: movie, navigationTransition: navigationTransition, studio: brand)
                                .contextMenu {
                                    Group {
                                        Button {
                                            viewModel.directPlaybackMovie = movie
                                        } label: {
                                            Label("Смотреть", systemImage: "play.fill")
                                        }
                                        
                                        NavigationLink(destination: DetailsView(movieId: movie.id, mediaType: movie.type, navigationTransitionID: nil, navigationTransitionNamespace: nil, initialStudio: brand)) {
                                            Label("Подробнее", systemImage: "info.circle")
                                        }
                                    }
                                    .tint(nil)
                                }
                                .onAppear {
                                    if movie.artworkIdentifier == viewModel.items.last?.artworkIdentifier && !viewModel.needsContinuation {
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
                studioToolbarTitle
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
        .fullScreenCover(item: $viewModel.playerConfig) { config in
            PlayerView(config: config)
                .preferredColorScheme(.dark)
                .environment(\.colorScheme, .dark)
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
