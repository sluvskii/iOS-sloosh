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
            let result = try await MoviesRepository.shared.getCollection(id: studioId, page: 1, force: force)
            self.items = uniqueItems(result.items)
            self.currentPage = 1
            self.totalPages = result.totalPages
            self.hasError = false
        } catch {
            if self.items.isEmpty {
                self.hasError = true
            }
        }
    }
    
    func loadNextPage() async {
        guard !isLoading, !isAppending, currentPage < totalPages else { return }
        isAppending = true
        let nextPage = currentPage + 1
        
        do {
            let result = try await MoviesRepository.shared.getCollection(id: studioId, page: nextPage)
            let newItems = uniqueItems(result.items, excluding: items)
            self.items.append(contentsOf: newItems)
            self.currentPage = nextPage
            self.totalPages = result.totalPages
        } catch {
            // End of pages or network error
        }
        
        isAppending = false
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
}
