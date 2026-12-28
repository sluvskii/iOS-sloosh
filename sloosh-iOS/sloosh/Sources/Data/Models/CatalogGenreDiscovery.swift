import Foundation

/// Stable local artwork identity, Russian presentation and the API's actual
/// genre token are deliberately separate. Never derive a route from artwork.
enum CatalogGenreDiscovery: String, CaseIterable, Identifiable {
    case action, comedy, drama, scifi, thriller, horror, mystery, romance
    case adventure, fantasy, animation, crime, family, anime
    case documentary, history, music, war, western
    case tvMovie = "tv_movie"
    case kids, reality, talk, news, soap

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
        }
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
        case .kids, .reality, .talk, .news, .soap: return "tv"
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

    static var genres: [Self] { allCases.filter { !$0.isFormat } }
    static var formats: [Self] { allCases.filter { $0.isFormat } }
}
