import Foundation

/// Единый набор категорий для пользовательских медиа-коллекций («Избранное», «Продолжить», «Загрузки»).
enum MediaCollectionCategory: String, CaseIterable, Hashable, Identifiable {
    case all = "Все"
    case movies = "Фильмы"
    case tvShows = "Сериалы"
    case cartoons = "Мульты"
    case anime = "Аниме"

    var id: Self { self }
    var title: String { rawValue }

    var icon: String {
        switch self {
        case .all: return "square.grid.2x2.fill"
        case .movies: return "movieclapper.fill"
        case .tvShows: return "tv.fill"
        case .cartoons: return "teddybear.fill"
        case .anime: return "character.ja"
        }
    }

    var filterType: String? {
        switch self {
        case .all: return nil
        case .movies: return "movie"
        case .tvShows: return "tv"
        case .cartoons: return "cartoon"
        case .anime: return "anime"
        }
    }

    /// Проверяет, принадлежит ли название к аниме, когда жанры недоступны.
    static func isAnimeTitle(_ title: String?) -> Bool {
        guard let t = title?.lowercased() else { return false }
        let words = t.components(separatedBy: .punctuationCharacters.union(.whitespaces))
        return words.contains("аниме") || words.contains("anime")
    }

    /// Проверяет, принадлежит ли название к мультфильмам, когда жанры недоступны.
    static func isCartoonTitle(_ title: String?) -> Bool {
        guard let t = title?.lowercased() else { return false }
        let words = t.components(separatedBy: .punctuationCharacters.union(.whitespaces))
        return words.contains("мультфильм") || words.contains("мультфильмы")
    }

    /// Нормализует строковый тип медиа к базовым значениям (`movie`, `tv`, `cartoon`, `anime`).
    private static func normalizedType(_ mediaType: String?) -> String? {
        guard let raw = mediaType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return nil
        }
        switch raw {
        case "movie", "film":
            return "movie"
        case "tv", "serial", "series":
            return "tv"
        case "cartoon", "cartoons", "animation":
            return "cartoon"
        case "anime":
            return "anime"
        default:
            return raw
        }
    }

    /// Определяет, относится ли элемент к категории «Аниме».
    static func isAnime(mediaType: String?, title: String?, genreTokens: [String] = []) -> Bool {
        if normalizedType(mediaType) == "anime" {
            return true
        }
        let lowerGenres = genreTokens.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if lowerGenres.contains("аниме") || lowerGenres.contains("anime") {
            return true
        }
        return isAnimeTitle(title)
    }

    /// Определяет, относится ли элемент к категории «Мульты» (не перехватывая аниме).
    static func isCartoon(mediaType: String?, title: String?, genreTokens: [String] = []) -> Bool {
        guard !isAnime(mediaType: mediaType, title: title, genreTokens: genreTokens) else {
            return false
        }
        if normalizedType(mediaType) == "cartoon" {
            return true
        }
        let lowerGenres = genreTokens.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if lowerGenres.contains("16") || lowerGenres.contains("мультфильм") || lowerGenres.contains("animation") {
            return true
        }
        return isCartoonTitle(title)
    }

    /// Проверяет, подходит ли элемент коллекции под категорию.
    func matches(mediaType: String?, title: String?, genreTokens: [String] = []) -> Bool {
        let anime = Self.isAnime(mediaType: mediaType, title: title, genreTokens: genreTokens)
        let cartoon = !anime && Self.isCartoon(mediaType: mediaType, title: title, genreTokens: genreTokens)
        let type = Self.normalizedType(mediaType)
        switch self {
        case .all:
            return true
        case .movies:
            return type == "movie" && !cartoon && !anime
        case .tvShows:
            return type == "tv" && !cartoon && !anime
        case .cartoons:
            return cartoon
        case .anime:
            return anime
        }
    }

    /// Фильтрует коллекцию элементов под выбранную категорию.
    func filter<Item>(
        _ items: [Item],
        mediaType: (Item) -> String?,
        title: (Item) -> String?,
        genreTokens: ((Item) -> [String])? = nil
    ) -> [Item] {
        guard self != .all else { return items }
        return items.filter {
            matches(mediaType: mediaType($0), title: title($0), genreTokens: genreTokens?($0) ?? [])
        }
    }

    /// Подсчитывает количество элементов по всем категориям за один проход.
    static func counts<Item>(
        for items: [Item],
        mediaType: (Item) -> String?,
        title: (Item) -> String?,
        genreTokens: ((Item) -> [String])? = nil
    ) -> [MediaCollectionCategory: Int] {
        var result: [MediaCollectionCategory: Int] = [
            .all: items.count,
            .movies: 0,
            .tvShows: 0,
            .cartoons: 0,
            .anime: 0
        ]
        for item in items {
            let type = mediaType(item)
            let name = title(item)
            let genres = genreTokens?(item) ?? []
            if isAnime(mediaType: type, title: name, genreTokens: genres) {
                result[.anime, default: 0] += 1
            } else if isCartoon(mediaType: type, title: name, genreTokens: genres) {
                result[.cartoons, default: 0] += 1
            } else if normalizedType(type) == "movie" {
                result[.movies, default: 0] += 1
            } else if normalizedType(type) == "tv" {
                result[.tvShows, default: 0] += 1
            }
        }
        return result
    }
}
