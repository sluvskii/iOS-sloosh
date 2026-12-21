import SwiftUI

public struct MovieSelectorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var repo = MoviesRepository.shared

    @State private var query: String = ""
    @State private var searchResults: [MediaDto] = []
    @State private var popularMovies: [MediaDto] = []
    @State private var isLoading: Bool = false
    @ObservedObject private var network = NetworkMonitor.shared
    @State private var retry = 0
    @State private var failed = false
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    public let onSelect: (MediaCardPayload) -> Void

    public init(onSelect: @escaping (MediaCardPayload) -> Void) {
        self.onSelect = onSelect
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                // Liquid Glass Search Bar
                searchBar

                if !network.isConnected || failed {
                    ContentUnavailableView {
                        Label(network.isConnected ? "Не удалось загрузить фильмы" : "Нет сети",
                              systemImage: network.isConnected ? "exclamationmark.circle" : "wifi.slash")
                    } description: {
                        Text("Проверьте подключение и повторите попытку.")
                    } actions: {
                        Button("Повторить") { retry += 1 }.disabled(!network.isConnected)
                    }
                } else if isLoading {
                    VStack(spacing: 12) {
                        Spacer()
                        ProgressView("Поиск...")
                            .tint(Color.primary)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if term.isEmpty && !popularMovies.isEmpty {
                    trendingSection
                } else if searchResults.isEmpty {
                    VStack {
                        Spacer()
                        AppEmptyStateView(
                            icon: "film",
                            title: "Ничего не найдено",
                            description: "Попробуйте изменить поисковый запрос"
                        )
                        Spacer()
                    }
                } else {
                    resultsGrid(searchResults)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .navigationTitle("Прикрепить фильм")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundStyle(.primary)
                            .glassForeground()
                    }
                    .tint(.primary)
                    .accessibilityLabel("Закрыть")
                }
            }
            .task(id: "\(network.isConnected)-\(retry)-\(term)") {
                let requested = term
                failed = false
                guard network.isConnected else { return }
                isLoading = true
                defer { if !Task.isCancelled { isLoading = false } }
                do {
                    if requested.isEmpty {
                        let items = try await repo.getPopularMovies(page: 1)
                        if !Task.isCancelled { popularMovies = items }
                    } else {
                        try await Task.sleep(for: .milliseconds(260))
                        let items = try await repo.searchMovies(query: requested, page: 1)
                        if !Task.isCancelled { searchResults = items }
                    }
                } catch {
                    if !Task.isCancelled { failed = true }
                }
            }
        }
        .tint(Color.primary)
        .presentationBackground { Color.clear.glassEffect(in: .rect) }
        .presentationDragIndicator(.visible)
        .presentationDetents([.medium, .large])
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)

            TextField("Название фильма или сериала", text: $query)
                .font(.system(size: 15))
                .foregroundColor(.primary)
                .autocorrectionDisabled()

            if !query.isEmpty {
                Button {
                    query = ""
                    searchResults = []
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    private var trendingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("ПОПУЛЯРНОЕ СЕЙЧАС")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)

            resultsGrid(popularMovies)
        }
    }

    private func resultsGrid(_ items: [MediaDto]) -> some View {
        let columns = [
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12)
        ]

        return ScrollView {
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(items, id: \.artworkIdentifier) { movie in
                    Button {
                        selectMovie(movie)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            ZStack(alignment: .topLeading) {
                                AsyncCachedImage(
                                    url: movie.displayPosterUrl.flatMap { URL(string: $0) },
                                    maxPixelSize: 640,
                                    revealStyle: .vignetteMaterialize(cornerRadius: 12)
                                ) {
                                    PosterShimmerPlaceholder(cornerRadius: 12, seed: movie.displayPosterUrl)
                                        .aspectRatio(2/3, contentMode: .fit)
                                } content: { image in
                                    Image(uiImage: image)
                                        .resizable()
                                        .aspectRatio(2/3, contentMode: .fill)
                                } fallback: {
                                    FallbackPosterView(cornerRadius: 12)
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                                if let rating = movie.rating ?? movie.ratings?.kp, rating > 0 {
                                    MediaCardBadge(style: .rating(rating), size: .compact)
                                        .padding(5)
                                }
                            }

                            Text(movie.displayTitle)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.primary)
                                .lineLimit(1)

                            if let year = movie.year?.stringValue, !year.isEmpty {
                                Text(year)
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .scrollEdgeEffectStyle(.soft, for: .all)
    }

    private func selectMovie(_ movie: MediaDto) {
        SlooshHaptics.selection()
        let ratingValue = movie.rating ?? movie.ratings?.kp
        let payload = MediaCardPayload(
            mediaId: movie.id,
            type: movie.type ?? "movie",
            title: movie.displayTitle,
            posterUrl: movie.displayPosterUrl,
            rating: ratingValue,
            year: movie.year?.stringValue
        )
        onSelect(payload)
        dismiss()
    }
}
