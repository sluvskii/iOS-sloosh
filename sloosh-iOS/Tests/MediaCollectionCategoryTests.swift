import Foundation

@main
struct MediaCollectionCategoryTests {
    private struct Item: Equatable {
        let type: String?
        let title: String?
        let genres: [String]

        init(type: String?, title: String?, genres: [String] = []) {
            self.type = type
            self.title = title
            self.genres = genres
        }
    }

    static func main() {
        var count = 0
        func check(_ condition: Bool, _ description: String) {
            precondition(condition, description)
            count += 1
        }

        let items = [
            Item(type: "movie", title: "Интерстеллар"),
            Item(type: "movie", title: "Доктор Стрэндж: В мультивселенной безумия"),
            Item(type: "movie", title: "Мультиверс"),
            Item(type: "movie", title: "Шрек · мультфильм"),
            Item(type: "tv", title: "Разделение"),
            Item(type: "tv", title: "Атака титанов · аниме"),
            Item(type: nil, title: "Смешарики (мультфильмы)"),
            Item(type: "tv", title: "Клинок, рассекающий демонов", genres: ["Аниме", "16"]),
            Item(type: "movie", title: "Головоломка", genres: ["16", "Мультфильм"])
        ]

        let counts = MediaCollectionCategory.counts(
            for: items,
            mediaType: \.type,
            title: \.title,
            genreTokens: \.genres
        )
        check(counts[.all] == 9, "All category includes every item")
        check(counts[.movies] == 3, "Movies excludes cartoon/anime items while keeping Мультиверс")
        check(counts[.tvShows] == 1, "TV shows excludes anime/cartoon items")
        check(counts[.cartoons] == 3, "Cartoons captures мультфильм/мультфильмы and genre 16 without anime")
        check(counts[.anime] == 2, "Anime captures anime titles and anime genre tokens")

        for category in MediaCollectionCategory.allCases {
            let filtered = category.filter(
                items,
                mediaType: \.type,
                title: \.title,
                genreTokens: \.genres
            )
            check(filtered.count == counts[category], "Filter count must match counts[\(category.rawValue)]")
        }

        check(!MediaCollectionCategory.isCartoonTitle("Мультиверс"), "Must not false-positive on Мультиверс")
        check(MediaCollectionCategory.isCartoonTitle("Человек-паук (мультфильм)"), "Detects мультфильм")
        check(!MediaCollectionCategory.isCartoonTitle("Наруто АНИМЕ"), "Anime titles are separated from cartoons")
        check(MediaCollectionCategory.isAnimeTitle("Наруто АНИМЕ"), "Detects case-insensitive аниме")
        check(MediaCollectionCategory.isAnimeTitle("Attack on Titan Anime"), "Detects English anime")

        print("PASS: \(count) media collection category cases")
    }
}
