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
            self.items = cached.items
            self.totalPages = cached.totalPages
        }
        Task {
            await loadInitial(force: false)
        }
    }
    
    func loadInitial(force: Bool = false) async {
        guard !isLoading else { return }
        isLoading = true
        hasError = false
        defer { isLoading = false }
        
        do {
            let result = try await MoviesRepository.shared.getCollection(id: studioId, page: 1, force: force)
            self.items = result.items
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
            let newItems = result.items.filter { newItem in
                !self.items.contains { $0.id == newItem.id }
            }
            self.items.append(contentsOf: newItems)
            self.currentPage = nextPage
            self.totalPages = result.totalPages
        } catch {
            // End of pages or network error
        }
        
        isAppending = false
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
    @Environment(\.colorScheme) private var colorScheme
    @State private var scrollOffset: CGFloat = 0

    init(brand: StudioBrand) {
        self.brand = brand
        self.studioId = brand.id
        self.studioName = brand.name
        _viewModel = StateObject(wrappedValue: StudioCatalogViewModel(studioId: brand.id, studioName: brand.name))
    }

    private var titleFallback: some View {
        Text(studioName)
            .font(.largeTitle.bold())
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .minimumScaleFactor(0.65)
            .padding(.horizontal, 12)
    }

    private var studioHeader: some View {
        // Reserve stable space while loading or switching from the text fallback.
        AsyncCachedImage(url: brand.logoURL, fallbackUrl: brand.fallbackLogoURL,
                         maxPixelSize: 720, revealsSmoothly: false) {
            titleFallback
        } content: { image in
            let ink = logoInk(image)
            let needsContrast = (ink == .dark && colorScheme == .dark) || (ink == .light && colorScheme == .light)
            Image(uiImage: image)
                .renderingMode(needsContrast ? .template : .original)
                .resizable()
                .scaledToFit()
                .foregroundStyle(.primary)
                .frame(maxWidth: 280, maxHeight: 88)
        } fallback: {
            titleFallback
        }
        .frame(maxWidth: .infinity)
        .frame(height: 112)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(studioName)
        .accessibilityAddTraits(.isHeader)
        .padding(.horizontal, 24)
        .padding(.top, 8)
    }

    private func logoInk(_ image: UIImage) -> StudioLogoContrast.Ink {
        guard let cgImage = image.cgImage else { return .mixed }
        let size = 64
        var rgba = [UInt8](repeating: 0, count: size * size * 4)
        let sampled = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                          bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        guard sampled else { return .mixed }
        return StudioLogoContrast.classify(premultipliedRGBA: rgba)
    }

    private var columns: [GridItem] {
        let spacing: CGFloat = cardDensity == .compact ? 8 : 16
        let minWidth: CGFloat = cardDensity == .compact ? 95 : 105
        return [GridItem(.adaptive(minimum: minWidth), spacing: spacing)]
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                studioHeader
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
                                    if movie.id == viewModel.items.last?.id {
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
                ToolbarScreenTitle(studioName)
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
