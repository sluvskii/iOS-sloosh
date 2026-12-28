import Foundation

/// Stable local artwork identity, Russian presentation and the API's actual
/// genre token are deliberately separate. Never derive a route from artwork.
enum CatalogGenreDiscovery: String, CaseIterable, Identifiable {
    case action, comedy, drama, scifi, thriller, horror, mystery, romance
    case adventure, fantasy, animation, crime, family, anime
    case documentary, history, music, war, western
    case tvMovie = "tv_movie"
    case kids, reality, talk, news, soap

    // Official composite TV labels from detail metadata. These have their own
    // lettering; they are not new filters in the curated discovery rails.
    case actionAdventureTV = "action_adventure_tv"
    case scifiFantasyTV = "scifi_fantasy_tv"
    case warPoliticsTV = "war_politics_tv"

    var id: String { rawValue }
    var assetName: String { "GenreMark-\(rawValue)" }

    var title: String {
        switch self {
        case .action: return "Боевик"
        case .comedy: return "Комедия"
        case .drama: return "Драма"
        case .scifi: return "Фантастика"
        case .thriller: return "Триллер"
        case .horror: return "Ужасы"
        case .mystery: return "Детектив"
        case .romance: return "Мелодрама"
        case .adventure: return "Приключения"
        case .fantasy: return "Фэнтези"
        case .animation: return "Мультфильм"
        case .crime: return "Криминал"
        case .family: return "Семейный"
        case .anime: return "Аниме"
        case .documentary: return "Документальный"
        case .history: return "История"
        case .music: return "Музыка"
        case .war: return "Военный"
        case .western: return "Вестерн"
        case .tvMovie: return "Телефильм"
        case .kids: return "Детский"
        case .reality: return "Реалити"
        case .talk: return "Ток-шоу"
        case .news: return "Новости"
        case .soap: return "Мыльная опера"
        case .actionAdventureTV: return "Боевик и приключения"
        case .scifiFantasyTV: return "НФ и фэнтези"
        case .warPoliticsTV: return "Война и политика"
        }
    }

    /// Artwork matching is strictly a presentation concern. Details supplies
    /// localized TMDB labels (and older sources may supply English or numeric
    /// labels); exact aliases may use the approved artwork without replacing
    /// the original genre token or movie/TV filter sent by the catalog link.
    static func wordmark(for genre: String) -> Self? {
        switch CatalogSearchQuery.key(genre) {
        case "28", "боевик", "боевики", "action", "экшн": return .action
        case "35", "комедия", "комедии", "comedy": return .comedy
        case "18", "драма", "драмы", "drama": return .drama
        case "878", "фантастика", "научная фантастика", "sci fi", "scifi", "science fiction": return .scifi
        case "53", "триллер", "триллеры", "thriller": return .thriller
        case "27", "ужасы", "ужас", "хоррор", "horror": return .horror
        case "9648", "детектив", "детективы", "mystery": return .mystery
        case "10749", "мелодрама", "мелодрамы", "романтика", "romance": return .romance
        case "12", "приключения", "приключение", "adventure", "adventures": return .adventure
        case "14", "фэнтези", "фентези", "fantasy": return .fantasy
        case "16", "мультфильм", "мультфильмы", "мультик", "анимация", "animation", "animated": return .animation
        case "80", "криминал", "криминальный", "crime": return .crime
        case "10751", "семейный", "семейное", "семья", "family": return .family
        case "аниме", "anime": return .anime
        case "99", "документальный", "документалка", "документальное", "documentary": return .documentary
        case "36", "история", "исторический", "history", "history movie": return .history
        case "10402", "музыка", "мюзикл", "музыкальный", "music", "musical": return .music
        case "10752", "военный", "война", "war": return .war
        case "37", "вестерн", "вестерны", "western": return .western
        case "10770", "телефильм", "tv movie": return .tvMovie
        case "10762", "детский", "детские", "kids", "children", "kids tv": return .kids
        case "10764", "реалити", "реалити шоу", "reality": return .reality
        case "10767", "ток шоу", "talk", "talk show": return .talk
        case "10763", "новости", "news": return .news
        case "10766", "мыльная опера", "soap", "soap opera": return .soap
        case "10759", "боевик и приключения", "приключения и боевик", "action adventure", "action and adventure": return .actionAdventureTV
        case "10765", "нф и фэнтези", "научная фантастика и фэнтези", "sci fi fantasy", "sci fi and fantasy", "scifi fantasy": return .scifiFantasyTV
        case "10768", "война и политика", "war politics", "war and politics": return .warPoliticsTV
        default: return nil
        }
    }

    static func presentationTitle(for genre: String) -> String {
        wordmark(for: genre)?.title ?? genre.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The two explicit branch-only aliases preserve animation within their
    /// genres without treating family films as Kids or nonexistent TV History
    /// as movie History. All other tokens reuse the existing search contract.
    var routeGenre: String {
        switch self {
        case .kids: return "kids_tv"
        case .history: return "history_movie"
        default: return title
        }
    }

    var filters: SearchFilters { SearchFilters(genres: routeGenre) }

    /// Exact scopes of the additional branch-specific TMDB genres. The API
    /// owns selection; this protects against a contradictory stale/legacy card.
    var requiredBranch: String? {
        switch self {
        case .history, .music, .tvMovie: return "movie"
        case .kids, .reality, .talk, .news, .soap, .actionAdventureTV, .scifiFantasyTV, .warPoliticsTV: return "tv"
        default: return nil
        }
    }

    func accepts(_ item: MediaDto) -> Bool {
        guard let requiredBranch else { return true }
        return CatalogArtworkIdentity(id: item.originalId?.stringValue, type: item.type)?.mediaType == requiredBranch
    }

    var isFormat: Bool {
        switch self {
        case .tvMovie, .kids, .reality, .talk, .news, .soap: return true
        default: return false
        }
    }

    var isDetailOnly: Bool {
        switch self {
        case .actionAdventureTV, .scifiFantasyTV, .warPoliticsTV: return true
        default: return false
        }
    }

    static var discoveryCases: [Self] { allCases.filter { !$0.isDetailOnly } }
    static var genres: [Self] { discoveryCases.filter { !$0.isFormat } }
    static var formats: [Self] { discoveryCases.filter { $0.isFormat } }
}
