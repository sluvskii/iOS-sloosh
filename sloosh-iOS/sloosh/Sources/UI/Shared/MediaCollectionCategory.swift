import Foundation

/// Единый набор категорий для пользовательских медиа-коллекций («Избранное», «Загрузки»).
enum MediaCollectionCategory: String, CaseIterable, Hashable, Identifiable {
    case all = "Все"
    case movies = "Фильмы"
    case tvShows = "Сериалы"
    case cartoons = "Мульты"

    var id: Self { self }
    var title: String { rawValue }

    var icon: String {
        switch self {
        case .all: return "square.grid.2x2.fill"
        case .movies: return "movieclapper.fill"
        case .tvShows: return "tv.fill"
        case .cartoons: return "teddybear.fill"
        }
    }

    var filterType: String? {
        switch self {
        case .all: return nil
        case .movies: return "movie"
        case .tvShows: return "tv"
        case .cartoons: return "cartoon"
        }
    }

    /// Проверяет, принадлежит ли название к мультфильмам или аниме, когда жанры недоступны.
    static func isCartoonTitle(_ title: String?) -> Bool {
        guard let t = title?.lowercased() else { return false }
        let words = t.components(separatedBy: .punctuationCharacters.union(.whitespaces))
        return words.contains("мультфильм") || words.contains("мультфильмы") || words.contains("аниме")
    }

    /// Проверяет, подходит ли элемент коллекции с типом `mediaType` и названием `title` под категорию.
    func matches(mediaType: String?, title: String?) -> Bool {
        let isCartoon = Self.isCartoonTitle(title)
        switch self {
        case .all:
            return true
        case .movies:
            return mediaType == "movie" && !isCartoon
        case .tvShows:
            return mediaType == "tv" && !isCartoon
        case .cartoons:
            return isCartoon
        }
    }

    /// Фильтрует коллекцию элементов под выбранную категорию.
    func filter<Item>(
        _ items: [Item],
        mediaType: (Item) -> String?,
        title: (Item) -> String?
    ) -> [Item] {
        guard self != .all else { return items }
        return items.filter { matches(mediaType: mediaType($0), title: title($0)) }
    }

    /// Подсчитывает количество элементов по всем категориям за один проход.
    static func counts<Item>(
        for items: [Item],
        mediaType: (Item) -> String?,
        title: (Item) -> String?
    ) -> [MediaCollectionCategory: Int] {
        var result: [MediaCollectionCategory: Int] = [
            .all: items.count,
            .movies: 0,
            .tvShows: 0,
            .cartoons: 0
        ]
        for item in items {
            let type = mediaType(item)
            let name = title(item)
            if isCartoonTitle(name) {
                result[.cartoons, default: 0] += 1
            } else if type == "movie" {
                result[.movies, default: 0] += 1
            } else if type == "tv" {
                result[.tvShows, default: 0] += 1
            }
        }
        return result
    }
}
