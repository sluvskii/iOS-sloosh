import Foundation

@main
struct MediaCollectionCategoryTests {
    private struct Item: Equatable {
        let type: String?
        let title: String?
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
            Item(type: nil, title: "Смешарики (мультфильмы)")
        ]

        let counts = MediaCollectionCategory.counts(for: items, mediaType: \.type, title: \.title)
        check(counts[.all] == 7, "All category includes every item")
        check(counts[.movies] == 3, "Movies excludes cartoon titles while keeping Мультиверс")
        check(counts[.tvShows] == 1, "TV shows excludes anime/cartoon titles")
        check(counts[.cartoons] == 3, "Cartoons captures мультфильм/мультфильмы/аниме regardless of mediaType")

        for category in MediaCollectionCategory.allCases {
            let filtered = category.filter(items, mediaType: \.type, title: \.title)
            check(filtered.count == counts[category], "Filter count must match counts[\(category.rawValue)]")
        }

        check(!MediaCollectionCategory.isCartoonTitle("Мультиверс"), "Must not false-positive on Мультиверс")
        check(MediaCollectionCategory.isCartoonTitle("Человек-паук (мультфильм)"), "Detects мультфильм")
        check(MediaCollectionCategory.isCartoonTitle("Наруто АНИМЕ"), "Detects case-insensitive аниме")

        print("PASS: \(count) media collection category cases")
    }
}
