import SwiftUI

struct PersonFilmFilters {
    enum Kind: String, CaseIterable {
        case all = "Все работы"
        case movie = "Фильмы"
        case tv = "Сериалы"

        func matches(_ item: MediaDto) -> Bool {
            switch self {
            case .all: return true
            case .movie: return item.type == "movie"
            case .tv: return item.type == "tv"
            }
        }
    }

    var kind: Kind = .all
    var order: PersonOrder = .popular
    var query = ""
    var searching = false

    func items(in works: [MediaDto]) -> [MediaDto] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = works.filter { item in
            kind.matches(item) && (term.isEmpty || item.displayTitle.localizedStandardContains(term)
                || item.originalTitle?.localizedStandardContains(term) == true)
        }
        return order.sorted(matches, year: { $0.effectiveYear }, rating: { $0.effectiveRating })
    }
}

struct PersonFilmographySection: View {
    let works: [MediaDto]
    @Binding var filters: PersonFilmFilters
    let namespace: Namespace.ID
    @FocusState private var focused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let items = filters.items(in: works)
        VStack(alignment: .leading, spacing: 12) {
            if works.isEmpty {
                ContentUnavailableView("Нет работ", systemImage: "film")
            } else {
                HStack(spacing: 8) {
                    kindMenu(count: items.count)
                    Spacer(minLength: 0)
                    Button {
                        filters.searching.toggle()
                        if !filters.searching { filters.query = "" }
                    } label: {
                        Image(systemName: filters.searching ? "xmark" : "magnifyingglass")
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(filters.searching ? "Закрыть поиск" : "Поиск по фильмографии")
                    orderMenu
                }
                if filters.searching {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Название фильма или сериала", text: $filters.query)
                            .focused($focused)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .onSubmit { focused = false }
                            .onAppear { focused = true }
                        if !filters.query.isEmpty {
                            Button { filters.query = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .accessibilityLabel("Очистить поиск")
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 46)
                    .glassEffect(.regular, in: Capsule())
                }
                if items.isEmpty {
                    ContentUnavailableView {
                        Label("Ничего не найдено", systemImage: "magnifyingglass")
                    } description: {
                        Text("Попробуйте другое название или измените фильтр.")
                    } actions: {
                        Button("Сбросить фильтры") { filters = PersonFilmFilters() }
                            .buttonStyle(.glass)
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 150 : 96),
                                                 spacing: 12, alignment: .top)], spacing: 16) {
                        ForEach(items, id: \.artworkIdentifier) { movie in
                            film(movie)
                        }
                    }
                }
            }
        }
        .tint(.white)
    }

    private func kindMenu(count: Int) -> some View {
        Menu {
            Picker("Тип", selection: $filters.kind) {
                ForEach(PersonFilmFilters.Kind.allCases, id: \.self) { kind in
                    let total = works.filter(kind.matches).count
                    if total > 0 || filters.kind == kind {
                        Text("\(kind.rawValue) · \(total)").tag(kind)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(filters.kind.rawValue).font(.headline)
                Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
                Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
            }
            .frame(minHeight: 44)
        }
    }

    private var orderMenu: some View {
        Menu {
            Picker("Сортировка", selection: $filters.order) {
                ForEach(PersonOrder.allCases, id: \.self) { option in
                    Text(option.rawValue).tag(option)
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .foregroundStyle(filters.order == .popular ? Color.white : Color.slooshAccent)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("Сортировка")
        .accessibilityValue(filters.order.rawValue)
    }

    private func film(_ movie: MediaDto) -> some View {
        let transitionID = "filmography_\(movie.artworkIdentifier)"
        return NavigationLink(destination: DetailsView(
            movieId: movie.id, mediaType: movie.type,
            navigationTransitionID: transitionID, navigationTransitionNamespace: namespace
        )) {
            MoviePosterCard(movie: movie)
                .cardZoomTransitionSource(id: transitionID, in: namespace, cornerRadius: 12)
        }
        .buttonStyle(.cardPress)
        .contextMenu {
            NavigationLink(destination: DetailsView(movieId: movie.id, mediaType: movie.type)) {
                Label("Подробнее", systemImage: "info.circle")
            }
        }
    }
}
