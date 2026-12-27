import Foundation
import SwiftUI

struct ApiEnvelope<T: Codable>: Codable {
    let success: Bool?
    let status: String?
    let data: T?
}

struct SearchCorrection: Codable {
    let from: String?
    let to: String?
    let kind: String?
    let confidence: String?
    let reason: String?
}
struct SearchQueryInfo: Codable {
    let raw: String?
    let resolved: String?
    let corrected: Bool?
    let correction: SearchCorrection?
}
struct SearchResponseMeta: Codable {
    let contractVersion: String?
    let globalSort: Bool?
    let sortScope: String?
    let insufficientMetadata: Int?
    let disclosures: [String]?
}
struct SearchSuggestionCorrection: Codable {
    let query: String
}
struct SearchSuggestionQuery: Codable {
    let corrections: [SearchSuggestionCorrection]?
}
struct SearchSuggestionsResponse: Codable {
    let suggestions: [MediaDto]?
    let query: SearchSuggestionQuery?
}
struct CatalogServerError: Codable, LocalizedError {
    let code: String?
    let message: String?
    var errorDescription: String? {
        // Never expose internal provider names/diagnostics in user-facing copy.
        switch code {
        case "unknown_country": return "Не удалось распознать страну. Измените фильтр."
        case "unknown_genre", "genre_scope_empty": return "Не удалось применить жанры. Измените фильтры."
        case "unknown_studio": return "Не удалось распознать студию. Измените фильтр."
        case "unsupported_filter_combination", "empty_scope": return "Эти условия нельзя сочетать. Измените фильтры."
        case "cursor_invalid", "cursor_mismatch", "cursor_not_supported": return "Продолжение поиска устарело. Обновите поиск."
        default: return "Не удалось применить запрос. Проверьте условия поиска."
        }
    }
}

struct MediaResponse: Codable {
    let page: Int?
    let results: [MediaDto]?
    let items: [MediaDto]?
    let pages: Int?
    let total: Int?
    let total_pages: Int?
    let total_results: Int?
    let totalPages: Int?
    let totalResults: Int?
    let nextCursor: String?
    let query: SearchQueryInfo?
    let meta: SearchResponseMeta?

    init(
        page: Int? = nil,
        results: [MediaDto]? = nil,
        items: [MediaDto]? = nil,
        pages: Int? = nil,
        total: Int? = nil,
        total_pages: Int? = nil,
        total_results: Int? = nil,
        totalPages: Int? = nil,
        totalResults: Int? = nil,
        nextCursor: String? = nil,
        query: SearchQueryInfo? = nil,
        meta: SearchResponseMeta? = nil
    ) {
        self.page = page
        self.results = results
        self.items = items
        self.pages = pages
        self.total = total
        self.total_pages = total_pages
        self.total_results = total_results
        self.totalPages = totalPages
        self.totalResults = totalResults
        self.nextCursor = nextCursor
        self.query = query
        self.meta = meta
    }
    
    var allItems: [MediaDto] {
        return items ?? results ?? []
    }
    
    var effectiveTotalPages: Int {
        return pages ?? total_pages ?? totalPages ?? 1
    }
    
    var effectiveTotalResults: Int {
        return total ?? total_results ?? totalResults ?? allItems.count
    }
}

enum AnyCodableValue: Codable {
    case int(Int)
    case string(String)
    case double(Double)
    
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
            return
        }
        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
            return
        }
        if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
            return
        }
        throw DecodingError.typeMismatch(AnyCodableValue.self, DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Wrong type for AnyCodableValue"))
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        }
    }
    
    var stringValue: String {
        switch self {
        case .int(let v): return String(v)
        case .string(let v): return v
        case .double(let v): return String(v)
        }
    }

    var intValue: Int? {
        switch self {
        case .int(let v): return v
        case .string(let v): return Int(v)
        case .double(let v): return Int(v)
        }
    }
}

struct MediaDto: Codable, Identifiable {
    var id: String { identifier } // Satisfies Identifiable using our custom identifier
    let originalId: AnyCodableValue?
    let title: String?
    let originalTitle: String?
    let year: AnyCodableValue?
    let releaseDate: String?
    let rating: Double?
    let ratings: RatingsV2Dto?
    let poster: String?
    let posterUrl: String?
    let description: String?
    let type: String?
    let genres: [GenreDto]?
    let countries: [String]?
    let externalIds: ExternalIdsDto?
    let name: String?
    let poster_path: String?
    let backdrop: String?
    let backdrop_path: String?
    let logo: String?
    let textlessPoster: String?
    let textlessPosterUrl: String?
    
    enum CodingKeys: String, CodingKey {
        case originalId = "id"
        case title, originalTitle, year, releaseDate, rating, ratings, poster, posterUrl, description, type, genres, countries, externalIds, name, poster_path, backdrop, backdrop_path, logo, textlessPoster, textlessPosterUrl
    }

    init(
        originalId: AnyCodableValue? = nil,
        title: String? = nil,
        originalTitle: String? = nil,
        year: AnyCodableValue? = nil,
        releaseDate: String? = nil,
        rating: Double? = nil,
        ratings: RatingsV2Dto? = nil,
        poster: String? = nil,
        posterUrl: String? = nil,
        description: String? = nil,
        type: String? = nil,
        genres: [GenreDto]? = nil,
        countries: [String]? = nil,
        externalIds: ExternalIdsDto? = nil,
        name: String? = nil,
        poster_path: String? = nil,
        backdrop: String? = nil,
        backdrop_path: String? = nil,
        logo: String? = nil,
        textlessPoster: String? = nil,
        textlessPosterUrl: String? = nil
    ) {
        self.originalId = originalId
        self.title = title
        self.originalTitle = originalTitle
        self.year = year
        self.releaseDate = releaseDate
        self.rating = rating
        self.ratings = ratings
        self.poster = poster
        self.posterUrl = posterUrl
        self.description = description
        self.type = type
        self.genres = genres
        self.countries = countries
        self.externalIds = externalIds
        self.name = name
        self.poster_path = poster_path
        self.backdrop = backdrop
        self.backdrop_path = backdrop_path
        self.logo = logo
        self.textlessPoster = textlessPoster
        self.textlessPosterUrl = textlessPosterUrl
    }
    
    // Identifiable requirement helper
    var identifier: String {
        if let originalId = originalId?.stringValue, !originalId.isEmpty {
            return originalId
        }

        let titlePart = (title ?? name ?? originalTitle ?? "unknown")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let yearPart = year?.stringValue ?? ""
        let posterPart = (poster ?? posterUrl ?? poster_path ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let typePart = (type ?? "unknown").lowercased()

        return "fallback|\(typePart)|\(titlePart)|\(yearPart)|\(posterPart)"
    }
    
    /// UI reuse/transition identity only; keep raw API/playback IDs unchanged.
    var artworkIdentifier: String {
        CatalogArtworkIdentity(id: originalId?.stringValue, type: type)?.requestId ?? "\(type ?? "unknown")|\(identifier)"
    }

    var displayTitle: String {
        [title, name, originalTitle].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "Без названия"
    }
    
    private func matchesCachedArtwork(_ cached: MediaDetailsDto) -> Bool {
        guard let expected = CatalogArtworkIdentity(id: originalId?.stringValue, type: type) else { return false }
        let other = CatalogArtworkIdentity(id: cached.id, type: cached.type)
        if let expectedType = expected.mediaType, let otherType = other?.mediaType, expectedType != otherType { return false }
        if expected.isKinopoisk {
            return other?.requestId == expected.requestId || (cached.externalIds?.kp ?? cached.ids?.kp) == Int(expected.number)
        }
        return other?.requestId == expected.requestId
            || (other?.mediaType == expected.mediaType && (cached.externalIds?.tmdb ?? cached.ids?.tmdb) == Int(expected.number))
    }

    /// Textless candidates must be explicit or fetched with a typed identity.
    /// Never strip movie_/tv_/kp_ into a numeric proxy shared by other titles.
    func displayTextlessPosterUrl() -> String? {
        let id = originalId?.stringValue
        let item = MediaOverridesRepository.shared.catalogOverride(id: id, type: type, kpId: externalIds?.kp)
        if let chosen = item?.artworkURL(item?.textlessPosterUrl) ?? item?.artworkURL(item?.posterUrl) { return chosen }
        for candidate in [textlessPoster, textlessPosterUrl] {
            if let candidate, !candidate.isEmpty, !candidate.contains("/api/v1/images/posters/") {
                return normalizeImageUrl(path: candidate, id: id)
            }
        }
        if Thread.isMainThread, let id {
            let cached = MainActor.assumeIsolated { MoviesRepository.shared.getCachedDetails(id: id, type: type) }
            if let cached, matchesCachedArtwork(cached), let candidate = cached.textlessPoster ?? cached.textlessPosterUrl,
               !candidate.contains("/api/v1/images/posters/") {
                return normalizeImageUrl(path: candidate, id: id)
            }
        }
        return nil
    }

    func displayPosterUrl(forLogoMode: Bool) -> String? {
        let id = originalId?.stringValue
        if forLogoMode, let textless = displayTextlessPosterUrl() { return textless }
        let item = MediaOverridesRepository.shared.catalogOverride(id: id, type: type, kpId: externalIds?.kp)
        if let chosen = item?.artworkURL(item?.posterUrl) { return chosen }
        for candidate in [poster, posterUrl, poster_path] {
            if let candidate, !candidate.contains("/api/v1/images/posters/"),
               let url = normalizeImageUrl(path: candidate, id: id) { return url }
        }
        return nil
    }

    var displayPosterUrl: String? {
        displayPosterUrl(forLogoMode: UserDefaults.standard.bool(forKey: "useLogosInCatalog"))
    }

    var displayBackdropUrl: String? {
        let item = MediaOverridesRepository.shared.catalogOverride(id: originalId?.stringValue, type: type, kpId: externalIds?.kp)
        if let chosen = item?.artworkURL(item?.backdropUrl ?? item?.backdropUrls?.first) { return chosen }
        if let b = backdrop, !b.isEmpty {
            return normalizeImageUrl(path: b, id: originalId?.stringValue, isBackdrop: true) ?? b
        }
        if let path = backdrop_path, !path.isEmpty {
            let isLowQuality = UserDefaults.standard.string(forKey: "posterQuality") == "low"
            let targetSize = isLowQuality ? "w780" : "w1280"
            return normalizeImageUrl(path: path, id: originalId?.stringValue, isBackdrop: true) ?? (path.hasPrefix("http") ? path : "\(MoviesApi.activeImagesBaseURL)/api/v1/images/tmdb/\(targetSize)\(path)")
        }
        return displayPosterUrl
    }

    func displayLogoUrl(isCompact: Bool = true) -> String? {
        let origId = originalId?.stringValue
        let identity = CatalogArtworkIdentity(id: origId, type: type)
        func accepted(_ url: String) -> Bool {
            identity?.acceptsLogoURL(url) ?? !url.contains("/api/v1/images/logos/")
        }

        // 1. Check curated artwork overrides first
        if let overrideLogo = MediaOverridesRepository.shared.catalogOverride(id: origId, type: type, kpId: externalIds?.kp)?.logoUrl,
           !overrideLogo.isEmpty, accepted(overrideLogo) {
            let item = MediaOverridesRepository.shared.catalogOverride(id: origId, type: type, kpId: externalIds?.kp)
            let selected = item?.artworkURL(overrideLogo) ?? overrideLogo
            return isCompact ? adjustLogoUrl(urlStr: selected, targetSize: "w300") : selected
        }
        
        // 2. Check if MediaDto has a logo property
        if let l = logo, !l.isEmpty, accepted(l) {
            let normalized = normalizeImageUrl(path: l, id: origId) ?? l
            return isCompact ? adjustLogoUrl(urlStr: normalized, targetSize: "w300") : normalized
        }

        // 3. Check cached details in MoviesRepository
        if Thread.isMainThread, let idToLookup = origId {
            let cached = MainActor.assumeIsolated {
                MoviesRepository.shared.getCachedDetails(id: idToLookup, type: type)
            }
            if let cached, matchesCachedArtwork(cached), let cachedLogo = cached.logo, !cachedLogo.isEmpty, accepted(cachedLogo) {
                let normalized = normalizeImageUrl(path: cachedLogo, id: origId) ?? cachedLogo
                return isCompact ? adjustLogoUrl(urlStr: normalized, targetSize: "w300") : normalized
            }
        }
        
        // Missing artwork is resolved asynchronously by the typed artwork API.
        // Showing the title is safer than requesting another namespace's logo.
        return nil
    }

    var displayLogoUrl: String? {
        displayLogoUrl(isCompact: true)
    }

    var effectiveYear: Int? {
        if let y = year?.intValue, y > 1880, y < 2100 {
            return y
        }
        if let yRaw = year?.stringValue {
            let yStr = yRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let y = Int(yStr), y > 1880, y < 2100 {
                return y
            }
            if yStr.count >= 4, let y = Int(yStr.prefix(4)), y > 1880, y < 2100 {
                return y
            }
        }
        if let rel = releaseDate?.trimmingCharacters(in: .whitespacesAndNewlines), rel.count >= 4 {
            let prefix = String(rel.prefix(4))
            if let y = Int(prefix), y > 1880, y < 2100 {
                return y
            }
        }
        return nil
    }

    var displayYear: String? {
        if let y = effectiveYear {
            return String(y)
        }
        return nil
    }

    var effectiveRating: Double {
        if let r = rating, r > 0 { return r }
        if let kp = ratings?.kp, kp > 0 { return kp }
        if let imdb = ratings?.imdb, imdb > 0 { return imdb }
        if let tmdb = ratings?.tmdb, tmdb > 0 { return tmdb }
        return 0.0
    }

    var isMovieType: Bool {
        if let t = type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if t == "movie" || t == "film" || t == "cinema" {
                return true
            }
            if t == "tv" || t == "tv_series" || t == "series" || t == "mini_series" || t == "show" || t == "serial" {
                return false
            }
        }
        if let origId = originalId?.stringValue {
            if origId.hasPrefix("tv_") { return false }
            if origId.hasPrefix("movie_") { return true }
        }
        return true
    }

    var isTvType: Bool {
        if let t = type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if t == "tv" || t == "tv_series" || t == "series" || t == "mini_series" || t == "show" || t == "serial" {
                return true
            }
            if t == "movie" || t == "film" || t == "cinema" {
                return false
            }
        }
        if let origId = originalId?.stringValue {
            if origId.hasPrefix("tv_") { return true }
            if origId.hasPrefix("movie_") { return false }
        }
        return false
    }

    var isUnreleased: Bool {
        if let releaseDate = releaseDate, !releaseDate.isEmpty {
            let isoFormatter = ISO8601DateFormatter()
            isoFormatter.formatOptions = [.withFullDate]
            if let date = isoFormatter.date(from: releaseDate) {
                return date > Date()
            }
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "yyyy-MM-dd"
            if let date = df.date(from: releaseDate) {
                return date > Date()
            }
        }
        if let yearInt = effectiveYear {
            let currentYear = Calendar.current.component(.year, from: Date())
            if yearInt > currentYear {
                return true
            }
            if yearInt == currentYear {
                let hasRating = (rating != nil && rating! > 0) ||
                                (ratings?.kp != nil && ratings!.kp! > 0) ||
                                (ratings?.tmdb != nil && ratings!.tmdb! > 0) ||
                                (ratings?.imdb != nil && ratings!.imdb! > 0)
                if !hasRating {
                    return true
                }
            }
        }
        return false
    }
}

func adjustExternalImageUrl(urlStr: String, isLowQuality: Bool, isBackdrop: Bool = false) -> String {
    var result = urlStr
    let base = MoviesApi.activeImagesBaseURL
    
    // 0. Sanitize legacy / hardcoded domains to active base URL
    if result.contains("api-sloosh.vercel.app") {
        result = result.replacingOccurrences(of: "https://api-sloosh.vercel.app", with: base)
            .replacingOccurrences(of: "http://api-sloosh.vercel.app", with: base)
    }
    if result.contains("api.sloosh.workers.dev") && !base.contains("api.sloosh.workers.dev") {
        result = result.replacingOccurrences(of: "https://api.sloosh.workers.dev", with: base)
            .replacingOccurrences(of: "http://api.sloosh.workers.dev", with: base)
    }
    if result.contains("image.tmdb.org/t/p/") {
        result = result.replacingOccurrences(of: "https://image.tmdb.org/t/p/", with: "\(base)/api/v1/images/tmdb/")
            .replacingOccurrences(of: "http://image.tmdb.org/t/p/", with: "\(base)/api/v1/images/tmdb/")
    }
    
    // 1. Kinopoisk (Yandex Avatars: /orig vs /300x450)
    if result.contains("get-kinopoisk-image") || result.contains("mds.yandex.net") {
        if let lastSlashIndex = result.lastIndex(of: "/") {
            let prefix = result[..<lastSlashIndex]
            let suffix = isLowQuality ? "300x450" : "orig"
            result = String(prefix) + "/" + suffix
        }
    }
    // 2. TMDB Proxy (/api/v1/images/tmdb/<size>/<file>)
    else if result.contains("/api/v1/images/tmdb/") {
        let pathWithoutQuery = result.split(separator: "?", maxSplits: 1).first.map(String.init) ?? result
        let lowerPath = pathWithoutQuery.lowercased()
        let isVectorOrLogo = lowerPath.hasSuffix(".png") || lowerPath.hasSuffix(".svg")
        if isVectorOrLogo {
            if isLowQuality && result.contains("/original/") {
                result = result.replacingOccurrences(
                    of: "/api/v1/images/tmdb/original/",
                    with: "/api/v1/images/tmdb/w500/"
                )
            }
        } else {
            let targetSize = isBackdrop ? (isLowQuality ? "w780" : "w1280") : (isLowQuality ? "w185" : "w500")
            let pattern = #"/api/v1/images/tmdb/(w\d+|original)/"#
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "/api/v1/images/tmdb/\(targetSize)/")
            }
        }
    }
    // 3. Backend Kinopoisk backdrops proxy (/backdrops/:id/original vs /small)
    else if result.contains("/api/v1/images/backdrops/") {
        if isLowQuality {
            result = result.replacingOccurrences(of: "/original", with: "/small")
            result = result.replacingOccurrences(of: "/large", with: "/small")
        } else {
            result = result.replacingOccurrences(of: "/small", with: "/original")
            result = result.replacingOccurrences(of: "/large", with: "/original")
        }
    }
    // 4. Backend Kinopoisk proxy (/kp/ vs /kp_small/)
    else if result.contains("/api/v1/images/kp/") || result.contains("/api/v1/images/kp_small/") {
        if isLowQuality {
            result = result.replacingOccurrences(of: "/api/v1/images/kp/", with: "/api/v1/images/kp_small/")
        } else {
            result = result.replacingOccurrences(of: "/api/v1/images/kp_small/", with: "/api/v1/images/kp/")
        }
    }
    
    return result
}

func adjustLogoUrl(urlStr: String, targetSize: String = "w300") -> String {
    var result = urlStr
    let base = MoviesApi.activeImagesBaseURL
    
    // 0. Sanitize legacy / hardcoded domains to active base URL
    if result.contains("api-sloosh.vercel.app") {
        result = result.replacingOccurrences(of: "https://api-sloosh.vercel.app", with: base)
            .replacingOccurrences(of: "http://api-sloosh.vercel.app", with: base)
    }
    if result.contains("api.sloosh.workers.dev") && !base.contains("api.sloosh.workers.dev") {
        result = result.replacingOccurrences(of: "https://api.sloosh.workers.dev", with: base)
            .replacingOccurrences(of: "http://api.sloosh.workers.dev", with: base)
    }
    if result.contains("image.tmdb.org/t/p/") {
        result = result.replacingOccurrences(of: "https://image.tmdb.org/t/p/", with: "\(base)/api/v1/images/tmdb/")
            .replacingOccurrences(of: "http://image.tmdb.org/t/p/", with: "\(base)/api/v1/images/tmdb/")
    }
    
    // 1. TMDB Proxy (/api/v1/images/tmdb/<size>/<file>) -> replace with targetSize (e.g. w300)
    if result.contains("/api/v1/images/tmdb/") {
        let pattern = #"/api/v1/images/tmdb/(w\d+|original)/"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "/api/v1/images/tmdb/\(targetSize)/")
        }
    }
    // 2. Server logo proxy: /api/v1/images/logos/:id/(original|small)
    else if result.contains("/api/v1/images/logos/") {
        let isSmall = (targetSize == "w300" || targetSize == "small" || targetSize == "w185" || targetSize == "w154")
        let targetSegment = isSmall ? "small" : "original"
        let pattern = #"/api/v1/images/logos/([^/]+)/(original|small|w\d+)"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "/api/v1/images/logos/$1/\(targetSegment)")
        }
    }
    
    return result
}

func normalizeImageUrl(path: String?, id: String? = nil, isBackdrop: Bool = false) -> String? {
    if let p = path, p.contains("no-poster") {
        return nil
    }
    
    let baseUrl = MoviesApi.activeImagesBaseURL
    let isLowQuality = UserDefaults.standard.string(forKey: "posterQuality") == "low"
    
    var rawUrl = path
    if let url = rawUrl {
        if url.contains("no-poster") {
            return nil
        }
        rawUrl = adjustExternalImageUrl(urlStr: url, isLowQuality: isLowQuality, isBackdrop: isBackdrop)
    }
    
    if let val = rawUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
        if val.contains("no-poster") {
            return nil
        }
        if val.hasPrefix("http://") || val.hasPrefix("https://") {
            return adjustExternalImageUrl(urlStr: val, isLowQuality: isLowQuality, isBackdrop: isBackdrop)
        }
        if val.hasPrefix("/") {
            if val.hasSuffix(".jpg") || val.hasSuffix(".png") || val.hasSuffix(".jpeg") || val.hasSuffix(".webp") {
                var cleanPath = val
                let sizePattern = #"^/(w\d+|original)/"#
                if let regex = try? NSRegularExpression(pattern: sizePattern) {
                    let range = NSRange(cleanPath.startIndex..<cleanPath.endIndex, in: cleanPath)
                    cleanPath = regex.stringByReplacingMatches(in: cleanPath, options: [], range: range, withTemplate: "/")
                }
                let lowerClean = cleanPath.lowercased()
                let isVectorOrLogo = lowerClean.hasSuffix(".png") || lowerClean.hasSuffix(".svg")
                let targetSize: String
                if isVectorOrLogo {
                    targetSize = isLowQuality ? "w500" : "original"
                } else {
                    targetSize = isBackdrop ? (isLowQuality ? "w780" : "w1280") : (isLowQuality ? "w185" : "w500")
                }
                return "\(baseUrl)/api/v1/images/tmdb/\(targetSize)\(cleanPath)"
            }
            return (baseUrl + val).addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? (baseUrl + val)
        }
        if val.hasPrefix("api/") {
            return (baseUrl + "/" + val).addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? (baseUrl + "/" + val)
        }
    }
    
    return nil

}

struct MediaDetailsDto: Codable {
    let id: String?
    let title: String?
    let originalTitle: String?
    let description: String?
    let type: String?
    let year: Int?
    let releaseDate: String?
    let genres: [String]?
    let countries: [String]?
    let duration: Int?
    let poster: String?
    let backdrop: String?
    let backdrops: [String]?
    let logo: String?
    let textlessPoster: String?
    let textlessPosterUrl: String?
    let cast: [CastMemberDto]?
    let directors: [CrewMemberDto]?
    let writers: [CrewMemberDto]?
    let crew: [CrewMemberDto]?
    let trailers: [TrailerVideoDto]?
    let ratings: RatingsV2Dto?
    let ids: IdsDto?
    let externalIds: ExternalIdsDto?
    let productionCompanies: [ProductionCompanyDto]?
    let networks: [NetworkDto]?
    let collection: MovieCollectionDto?
    let similar: [MediaDto]?
    let budget: Int?
    let revenue: Int?
    let ageRating: String?
    let status: String?
    let nextEpisodeToAir: TvNextEpisodeDto?
    let seasons: [TvSeasonSummaryDto]?
    let availableLogos: [MediaImageItemDto]?
    let availablePosters: [MediaImageItemDto]?
    let availableBackdrops: [MediaImageItemDto]?
    
    enum CodingKeys: String, CodingKey {
        case id, title, originalTitle, description, type, year, releaseDate
        case genres, countries, duration, poster, backdrop, backdrops, logo, textlessPoster, textlessPosterUrl, cast, directors, writers, crew, trailers
        case ratings, ids, externalIds, productionCompanies, networks, collection, similar
        case budget, revenue, ageRating, status, nextEpisodeToAir, seasons
        case availableLogos, availablePosters, availableBackdrops
    }

    init(
        id: String? = nil,
        title: String? = nil,
        originalTitle: String? = nil,
        description: String? = nil,
        type: String? = nil,
        year: Int? = nil,
        releaseDate: String? = nil,
        genres: [String]? = nil,
        countries: [String]? = nil,
        duration: Int? = nil,
        poster: String? = nil,
        backdrop: String? = nil,
        backdrops: [String]? = nil,
        logo: String? = nil,
        textlessPoster: String? = nil,
        textlessPosterUrl: String? = nil,
        cast: [CastMemberDto]? = nil,
        directors: [CrewMemberDto]? = nil,
        writers: [CrewMemberDto]? = nil,
        crew: [CrewMemberDto]? = nil,
        trailers: [TrailerVideoDto]? = nil,
        ratings: RatingsV2Dto? = nil,
        ids: IdsDto? = nil,
        externalIds: ExternalIdsDto? = nil,
        productionCompanies: [ProductionCompanyDto]? = nil,
        networks: [NetworkDto]? = nil,
        collection: MovieCollectionDto? = nil,
        similar: [MediaDto]? = nil,
        budget: Int? = nil,
        revenue: Int? = nil,
        ageRating: String? = nil,
        status: String? = nil,
        nextEpisodeToAir: TvNextEpisodeDto? = nil,
        seasons: [TvSeasonSummaryDto]? = nil,
        availableLogos: [MediaImageItemDto]? = nil,
        availablePosters: [MediaImageItemDto]? = nil,
        availableBackdrops: [MediaImageItemDto]? = nil
    ) {
        self.id = id
        self.title = title
        self.originalTitle = originalTitle
        self.description = description
        self.type = type
        self.year = year
        self.releaseDate = releaseDate
        self.genres = genres
        self.countries = countries
        self.duration = duration
        self.poster = poster
        self.backdrop = backdrop
        self.backdrops = backdrops
        self.logo = logo
        self.textlessPoster = textlessPoster
        self.textlessPosterUrl = textlessPosterUrl
        self.cast = cast
        self.directors = directors
        self.writers = writers
        self.crew = crew
        self.trailers = trailers
        self.ratings = ratings
        self.ids = ids
        self.externalIds = externalIds ?? (ids != nil ? ExternalIdsDto(kp: ids?.kp, tmdb: ids?.tmdb, imdb: ids?.imdb) : nil)
        self.productionCompanies = productionCompanies
        self.networks = networks
        self.collection = collection
        self.similar = similar
        self.budget = budget
        self.revenue = revenue
        self.ageRating = ageRating
        self.status = status
        self.nextEpisodeToAir = nextEpisodeToAir
        self.seasons = seasons
        self.availableLogos = availableLogos
        self.availablePosters = availablePosters
        self.availableBackdrops = availableBackdrops
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        if let idStr = try? container.decodeIfPresent(String.self, forKey: .id) {
            self.id = idStr
        } else if let idInt = try? container.decodeIfPresent(Int.self, forKey: .id) {
            self.id = String(idInt)
        } else {
            self.id = nil
        }
        
        self.title = try? container.decodeIfPresent(String.self, forKey: .title)
        self.originalTitle = try? container.decodeIfPresent(String.self, forKey: .originalTitle)
        self.description = try? container.decodeIfPresent(String.self, forKey: .description)
        self.type = try? container.decodeIfPresent(String.self, forKey: .type)
        
        if let yearInt = try? container.decodeIfPresent(Int.self, forKey: .year) {
            self.year = yearInt
        } else if let yearStr = try? container.decodeIfPresent(String.self, forKey: .year), let y = Int(yearStr) {
            self.year = y
        } else {
            self.year = nil
        }
        
        self.releaseDate = try? container.decodeIfPresent(String.self, forKey: .releaseDate)
        
        if let stringGenres = try? container.decodeIfPresent([String].self, forKey: .genres) {
            self.genres = stringGenres
        } else if let objectGenres = try? container.decodeIfPresent([GenreDto].self, forKey: .genres) {
            self.genres = objectGenres.compactMap { $0.name }.filter { !$0.isEmpty }
        } else {
            self.genres = nil
        }
        
        if let rawCountries = try? container.decodeIfPresent([String].self, forKey: .countries) {
            self.countries = rawCountries.map { CountryLocalizer.format($0) }.filter { !$0.isEmpty }
        } else {
            self.countries = nil
        }
        self.duration = try? container.decodeIfPresent(Int.self, forKey: .duration)
        self.poster = try? container.decodeIfPresent(String.self, forKey: .poster)
        self.backdrop = try? container.decodeIfPresent(String.self, forKey: .backdrop)
        self.backdrops = try? container.decodeIfPresent([String].self, forKey: .backdrops)
        self.logo = try? container.decodeIfPresent(String.self, forKey: .logo)
        self.textlessPoster = try? container.decodeIfPresent(String.self, forKey: .textlessPoster)
        self.textlessPosterUrl = try? container.decodeIfPresent(String.self, forKey: .textlessPosterUrl)
        self.cast = try? container.decodeIfPresent([CastMemberDto].self, forKey: .cast)
        self.directors = try? container.decodeIfPresent([CrewMemberDto].self, forKey: .directors)
        self.writers = try? container.decodeIfPresent([CrewMemberDto].self, forKey: .writers)
        self.crew = try? container.decodeIfPresent([CrewMemberDto].self, forKey: .crew)
        self.trailers = try? container.decodeIfPresent([TrailerVideoDto].self, forKey: .trailers)
        self.ratings = try? container.decodeIfPresent(RatingsV2Dto.self, forKey: .ratings)
        
        let decodedIds = try? container.decodeIfPresent(IdsDto.self, forKey: .ids)
        let decodedExt = try? container.decodeIfPresent(ExternalIdsDto.self, forKey: .externalIds)
        if let ids = decodedIds {
            self.ids = ids
            self.externalIds = decodedExt ?? ExternalIdsDto(kp: ids.kp, tmdb: ids.tmdb, imdb: ids.imdb)
        } else if let ext = decodedExt {
            self.externalIds = ext
            self.ids = IdsDto(kp: ext.kp, imdb: ext.imdb, tmdb: ext.tmdb)
        } else {
            self.ids = nil
            self.externalIds = nil
        }

        self.productionCompanies = try? container.decodeIfPresent([ProductionCompanyDto].self, forKey: .productionCompanies)
        self.networks = try? container.decodeIfPresent([NetworkDto].self, forKey: .networks)
        self.collection = try? container.decodeIfPresent(MovieCollectionDto.self, forKey: .collection)
        self.similar = try? container.decodeIfPresent([MediaDto].self, forKey: .similar)
        
        if let b = try? container.decodeIfPresent(Int.self, forKey: .budget) {
            self.budget = b
        } else if let bDbl = try? container.decodeIfPresent(Double.self, forKey: .budget) {
            self.budget = Int(bDbl)
        } else {
            self.budget = nil
        }
        
        if let r = try? container.decodeIfPresent(Int.self, forKey: .revenue) {
            self.revenue = r
        } else if let rDbl = try? container.decodeIfPresent(Double.self, forKey: .revenue) {
            self.revenue = Int(rDbl)
        } else {
            self.revenue = nil
        }

        self.ageRating = try? container.decodeIfPresent(String.self, forKey: .ageRating)
        self.status = try? container.decodeIfPresent(String.self, forKey: .status)
        self.nextEpisodeToAir = try? container.decodeIfPresent(TvNextEpisodeDto.self, forKey: .nextEpisodeToAir)
        self.seasons = try? container.decodeIfPresent([TvSeasonSummaryDto].self, forKey: .seasons)
        self.availableLogos = try? container.decodeIfPresent([MediaImageItemDto].self, forKey: .availableLogos)
        self.availablePosters = try? container.decodeIfPresent([MediaImageItemDto].self, forKey: .availablePosters)
        self.availableBackdrops = try? container.decodeIfPresent([MediaImageItemDto].self, forKey: .availableBackdrops)
    }
    
    var rating: Double? {
        ratings?.kp ?? ratings?.imdb ?? ratings?.tmdb
    }

    var isUnreleased: Bool {
        if let status = status?.lowercased() {
            if ["planned", "in production", "post production", "rumored", "upcoming"].contains(status) {
                return true
            }
        }
        if let releaseDate = releaseDate, !releaseDate.isEmpty {
            let isoFormatter = ISO8601DateFormatter()
            isoFormatter.formatOptions = [.withFullDate]
            if let date = isoFormatter.date(from: releaseDate) {
                return date > Date()
            }
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "yyyy-MM-dd"
            if let date = df.date(from: releaseDate) {
                return date > Date()
            }
        }
        if let year = year {
            let currentYear = Calendar.current.component(.year, from: Date())
            if year > currentYear {
                return true
            }
            if year == currentYear {
                let hasRating = (ratings?.kp != nil && ratings!.kp! > 0) ||
                                (ratings?.tmdb != nil && ratings!.tmdb! > 0) ||
                                (ratings?.imdb != nil && ratings!.imdb! > 0)
                if !hasRating {
                    return true
                }
            }
        }
        return false
    }

    var formattedReleaseDate: String? {
        guard let releaseDate = releaseDate, !releaseDate.isEmpty else { return nil }
        let inputFormatter = DateFormatter()
        inputFormatter.locale = Locale(identifier: "en_US_POSIX")
        inputFormatter.dateFormat = "yyyy-MM-dd"
        guard let date = inputFormatter.date(from: releaseDate) else { return releaseDate }
        
        let outputFormatter = DateFormatter()
        outputFormatter.locale = Locale(identifier: "ru_RU")
        outputFormatter.dateFormat = "d MMMM yyyy"
        return outputFormatter.string(from: date)
    }

    static func formatMoney(_ amount: Int?) -> String? {
        guard let amount = amount, amount > 0 else { return nil }
        if amount >= 1_000_000_000 {
            let val = Double(amount) / 1_000_000_000.0
            return String(format: "$%.1f млрд", val).replacingOccurrences(of: ".0", with: "")
        } else if amount >= 1_000_000 {
            let val = Double(amount) / 1_000_000.0
            return String(format: "$%.1f млн", val).replacingOccurrences(of: ".0", with: "")
        } else if amount >= 1_000 {
            let val = Double(amount) / 1_000.0
            return String(format: "$%.0f тыс.", val)
        } else {
            return "$\(amount)"
        }
    }

    var formattedBudget: String? {
        Self.formatMoney(budget)
    }

    var formattedRevenue: String? {
        Self.formatMoney(revenue)
    }

    var displayPosterUrl: String? {
        if let id = id,
           let overridePoster = MediaOverridesRepository.shared.override(for: id, tmdbId: externalIds?.tmdb ?? ids?.tmdb, kpId: externalIds?.kp ?? ids?.kp, type: type)?.posterUrl,
           !overridePoster.isEmpty {
            let item = MediaOverridesRepository.shared.override(for: id, tmdbId: externalIds?.tmdb ?? ids?.tmdb, kpId: externalIds?.kp ?? ids?.kp, type: type)
            return item?.artworkURL(overridePoster)
        }
        return normalizeImageUrl(path: poster, id: id)
    }
    
    var displayBackdropUrl: String? {
        if let id = id,
           let override = MediaOverridesRepository.shared.override(for: id, tmdbId: externalIds?.tmdb ?? ids?.tmdb, kpId: externalIds?.kp ?? ids?.kp, type: type) {
            if let customBackdrop = override.backdropUrl, !customBackdrop.isEmpty {
                return override.artworkURL(customBackdrop) ?? customBackdrop
            }
            if let first = override.backdropUrls?.first, !first.isEmpty {
                return override.artworkURL(first) ?? first
            }
        }
        if let backdrop = backdrop, !backdrop.isEmpty {
            return normalizeImageUrl(path: backdrop, id: id, isBackdrop: true) ?? backdrop
        }
        if let poster = poster, !poster.isEmpty {
            return normalizeImageUrl(path: poster, id: id, isBackdrop: false) ?? poster
        }
        guard let validId = externalIds?.kp ?? ids?.kp ?? (id?.hasPrefix("kp_") == true ? Int(String(id!.dropFirst(3))) : nil), validId > 0 else { return nil }
        let isLowQuality = UserDefaults.standard.string(forKey: "posterQuality") == "low"
        let quality = isLowQuality ? "small" : "original"
        return "\(MoviesApi.activeImagesBaseURL)/api/v1/images/backdrops/\(validId)/\(quality)"
    }

    var displayBackdropUrls: [String] {
        if let id = id,
           let override = MediaOverridesRepository.shared.override(for: id, tmdbId: externalIds?.tmdb ?? ids?.tmdb, kpId: externalIds?.kp ?? ids?.kp, type: type) {
            if let customList = override.backdropUrls, !customList.isEmpty {
                return customList.compactMap { override.artworkURL($0) }
            }
            if let single = override.backdropUrl, !single.isEmpty {
                var list = [override.artworkURL(single) ?? single]
                if let backdrops = backdrops, !backdrops.isEmpty {
                    for b in backdrops {
                        let norm = normalizeImageUrl(path: b, id: id, isBackdrop: true) ?? b
                        if !list.contains(norm) && norm != single {
                            list.append(norm)
                        }
                    }
                }
                return list
            }
        }

        var list: [String] = []
        if let backdrops = backdrops, !backdrops.isEmpty {
            for b in backdrops {
                if let norm = normalizeImageUrl(path: b, id: id, isBackdrop: true), !norm.isEmpty {
                    if !list.contains(norm) {
                        list.append(norm)
                    }
                } else if !b.isEmpty && !list.contains(b) {
                    list.append(b)
                }
            }
        }
        if list.isEmpty, let single = displayBackdropUrl, !single.isEmpty {
            list.append(single)
        }
        return list
    }
    
    var previewBackdropUrl: String? {
        if let backdrop = backdrop, !backdrop.isEmpty {
            return normalizeImageUrl(path: backdrop, id: id, isBackdrop: false) ?? backdrop
        }
        if let poster = poster, !poster.isEmpty {
            return normalizeImageUrl(path: poster, id: id, isBackdrop: false) ?? poster
        }
        guard let validId = externalIds?.kp ?? ids?.kp ?? (id?.hasPrefix("kp_") == true ? Int(String(id!.dropFirst(3))) : nil), validId > 0 else { return nil }
        return "\(MoviesApi.activeImagesBaseURL)/api/v1/images/backdrops/\(validId)/small"
    }

    var displayLogoUrl: String? {
        if let id = id,
           let overrideLogo = MediaOverridesRepository.shared.override(for: id, tmdbId: externalIds?.tmdb ?? ids?.tmdb, kpId: externalIds?.kp ?? ids?.kp, type: type)?.logoUrl,
           !overrideLogo.isEmpty {
            let item = MediaOverridesRepository.shared.override(for: id, tmdbId: externalIds?.tmdb ?? ids?.tmdb, kpId: externalIds?.kp ?? ids?.kp, type: type)
            return item?.artworkURL(overrideLogo)
        }
        if let logo = logo, !logo.isEmpty, !logo.contains("/api/v1/images/logos/") {
            return normalizeImageUrl(path: logo, id: id) ?? logo
        }
        return nil
    }

    var identifiedStudio: StudioBrand? {
        for company in productionCompanies ?? [] {
            if let brand = StudioBrand.find(tmdbId: company.id, isNetwork: false) {
                return brand
            }
        }
        for network in networks ?? [] {
            if let brand = StudioBrand.find(tmdbId: network.id, isNetwork: true) {
                return brand
            }
        }
        return nil
    }

}

public struct GenreDto: Codable {
    public let id: String?
    public let name: String?

    public init(id: String? = nil, name: String? = nil) {
        self.id = id
        self.name = name
    }
    
    public var idString: String? { id }

    enum CodingKeys: String, CodingKey {
        case id, name
    }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let str = try? single.decode(String.self) {
            self.id = nil
            self.name = str
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let strId = try? container.decodeIfPresent(String.self, forKey: .id) {
            self.id = strId
        } else if let intId = try? container.decodeIfPresent(Int.self, forKey: .id) {
            self.id = String(intId)
        } else {
            self.id = nil
        }
        self.name = try? container.decodeIfPresent(String.self, forKey: .name)
    }
}

struct ExternalIdsDto: Codable {
    let kp: Int?
    let tmdb: Int?
    let imdb: String?

    init(kp: Int? = nil, tmdb: Int? = nil, imdb: String? = nil) {
        self.kp = kp
        self.tmdb = tmdb
        self.imdb = imdb
    }
}

struct RatingsV2Dto: Codable {
    let kp: Double?
    let imdb: Double?
    let tmdb: Double?
}

struct IdsDto: Codable {
    let kp: Int?
    let imdb: String?
    let tmdb: Int?

    init(kp: Int? = nil, imdb: String? = nil, tmdb: Int? = nil) {
        self.kp = kp
        self.imdb = imdb
        self.tmdb = tmdb
    }
}

enum CountryLocalizer {
    private static let countryCodeToRu: [String: String] = [
        "US": "США", "USA": "США", "GB": "Великобритания", "UK": "Великобритания",
        "RU": "Россия", "SU": "СССР", "FR": "Франция", "DE": "Германия",
        "IT": "Италия", "ES": "Испания", "JP": "Япония", "KR": "Южная Корея",
        "CN": "Китай", "HK": "Гонконг", "TW": "Тайвань", "CA": "Канада",
        "AU": "Австралия", "IN": "Индия", "TR": "Турция", "SE": "Швеция",
        "NO": "Норвегия", "DK": "Дания", "FI": "Финляндия", "NL": "Нидерланды",
        "BE": "Бельгия", "PL": "Польша", "CZ": "Чехия", "AT": "Австрия",
        "CH": "Швейцария", "IE": "Ирландия", "NZ": "Новая Зеландия", "ZA": "ЮАР",
        "IL": "Израиль", "UA": "Украина", "BY": "Беларусь", "KZ": "Казахстан",
        "TH": "Таиланд", "ID": "Индонезия", "IS": "Исландия", "GR": "Греция",
        "PT": "Португалия", "MX": "Мексика", "BR": "Бразилия", "AR": "Аргентина",
        "AE": "ОАЭ", "EG": "Египет", "GE": "Грузия", "AM": "Армения"
    ]

    private static let englishNameToRu: [String: String] = [
        "united states of america": "США",
        "united states": "США",
        "usa": "США",
        "united kingdom": "Великобритания",
        "great britain": "Великобритания",
        "uk": "Великобритания",
        "england": "Великобритания",
        "russia": "Россия",
        "russian federation": "Россия",
        "soviet union": "СССР",
        "ussr": "СССР",
        "france": "Франция",
        "germany": "Германия",
        "italy": "Италия",
        "spain": "Испания",
        "japan": "Япония",
        "south korea": "Южная Корея",
        "korea, republic of": "Южная Корея",
        "republic of korea": "Южная Корея",
        "korea": "Южная Корея",
        "china": "Китай",
        "hong kong": "Гонконг",
        "taiwan": "Тайвань",
        "canada": "Канада",
        "australia": "Австралия",
        "india": "Индия",
        "turkey": "Турция",
        "türkiye": "Турция",
        "sweden": "Швеция",
        "norway": "Норвегия",
        "denmark": "Дания",
        "finland": "Финляндия",
        "netherlands": "Нидерланды",
        "belgium": "Бельгия",
        "poland": "Польша",
        "czech republic": "Чехия",
        "czechia": "Чехия",
        "austria": "Австрия",
        "switzerland": "Швейцария",
        "ireland": "Ирландия",
        "new zealand": "Новая Зеландия",
        "south africa": "ЮАР",
        "israel": "Израиль",
        "ukraine": "Украина",
        "belarus": "Беларусь",
        "kazakhstan": "Казахстан",
        "thailand": "Таиланд",
        "indonesia": "Индонезия",
        "philippines": "Филиппины",
        "iceland": "Исландия",
        "greece": "Греция",
        "portugal": "Португалия",
        "united arab emirates": "ОАЭ",
        "uae": "ОАЭ",
        "mexico": "Мексика",
        "brazil": "Бразилия",
        "argentina": "Аргентина"
    ]

    static func format(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let upper = trimmed.uppercased()
        if let match = countryCodeToRu[upper] {
            return match
        }

        let lower = trimmed.lowercased()
        if let match = englishNameToRu[lower] {
            return match
        }

        if upper.count == 2 {
            let locale = Locale(identifier: "ru_RU")
            if let localized = locale.localizedString(forRegionCode: upper), !localized.isEmpty {
                return localized
            }
        }

        return trimmed
    }
}

struct SupportItemDto: Codable {
    let id: String?
    let name: String?
    let type: String?
    let text: String?
    let description: String?
    let contributions: [String]?
    let year: Int?
    let isActive: Bool?
}

struct TvEpisodeDetailsDto: Codable {
    let id: Int?
    let name: String?
    let overview: String?
    let airDate: String?
    let seasonNumber: Int?
    let episodeNumber: Int?
    let stillPath: String?
    let language: String?
    let ratings: EpisodeRatingsDto?
}

struct TvSeasonSummaryDto: Codable, Identifiable {
    let id: Int?
    let seasonNumber: Int?
    let name: String?
    let episodeCount: Int?
    let airDate: String?
    let poster: String?
}

struct TvNextEpisodeDto: Codable {
    let id: Int?
    let name: String?
    let overview: String?
    let airDate: String?
    let episodeNumber: Int?
    let seasonNumber: Int?
}

struct TvSeasonEpisodeDto: Codable, Identifiable {
    let id: Int?
    let name: String?
    let overview: String?
    let airDate: String?
    let episodeNumber: Int?
    let seasonNumber: Int?
    let stillPath: String?
    let voteAverage: Double?
    let duration: Int?
}

struct TvSeasonDto: Codable {
    let id: Int?
    let name: String?
    let overview: String?
    let seasonNumber: Int?
    let poster: String?
    let airDate: String?
    let episodes: [TvSeasonEpisodeDto]?
}

struct EpisodeRatingsDto: Codable {
    let kp: Double?
    let tmdb: Double?
    let imdb: Double?
}

// MARK: - Studios, Networks & Collections

struct ProductionCompanyDto: Codable, Identifiable, Hashable {
    let id: Int
    let name: String
    let logo: String?
    let logos: [String: String]?
    
    init(id: Int, name: String, logo: String? = nil, logos: [String: String]? = nil) {
        self.id = id
        self.name = name
        self.logo = logo
        self.logos = logos
    }
}

struct NetworkDto: Codable, Identifiable, Hashable {
    let id: Int
    let name: String
    let logo: String?
    let logos: [String: String]?
    
    init(id: Int, name: String, logo: String? = nil, logos: [String: String]? = nil) {
        self.id = id
        self.name = name
        self.logo = logo
        self.logos = logos
    }
}

struct CastMemberDto: Codable, Identifiable, Hashable {
    let id: Int
    let name: String
    let originalName: String?
    let character: String?
    let photo: String?
    
    init(id: Int, name: String, originalName: String? = nil, character: String? = nil, photo: String? = nil) {
        self.id = id
        self.name = name
        self.originalName = originalName
        self.character = character
        self.photo = photo
    }
}

struct CrewMemberDto: Codable, Identifiable, Hashable {
    let id: Int
    let name: String
    let originalName: String?
    let role: String?
    let photo: String?
    
    init(id: Int, name: String, originalName: String? = nil, role: String? = nil, photo: String? = nil) {
        self.id = id
        self.name = name
        self.originalName = originalName
        self.role = role
        self.photo = photo
    }
}

struct PersonDetailsDto: Codable, Identifiable {
    let id: Int
    let name: String
    let originalName: String?
    let biography: String?
    let birthday: String?
    let deathday: String?
    let placeOfBirth: String?
    let photo: String?
    let knownForDepartment: String?
    let department: String?
    let gender: Int?
    let filmography: [MediaDto]?
    let photos: [String]?
    let awards: String?
    let keyProjects: String?
    let interestingFact: String?

    var age: Int? {
        guard let birthday = birthday, !birthday.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        guard let birthDate = formatter.date(from: birthday) else { return nil }
        let calendar = Calendar.current
        let now = Date()
        let ageComponents = calendar.dateComponents([.year], from: birthDate, to: now)
        return ageComponents.year
    }

    var formattedBirthdayWithAge: String? {
        guard let birthday = birthday, !birthday.isEmpty else { return nil }
        let inputFormatter = DateFormatter()
        inputFormatter.dateFormat = "yyyy-MM-dd"
        guard let date = inputFormatter.date(from: birthday) else { return birthday }
        let outputFormatter = DateFormatter()
        outputFormatter.locale = Locale(identifier: "ru_RU")
        outputFormatter.dateFormat = "d MMMM yyyy"
        let dateStr = outputFormatter.string(from: date)
        if let age = age {
            let suffix: String
            let lastDigit = age % 10
            let lastTwoDigits = age % 100
            if lastTwoDigits >= 11 && lastTwoDigits <= 19 {
                suffix = "лет"
            } else if lastDigit == 1 {
                suffix = "год"
            } else if lastDigit >= 2 && lastDigit <= 4 {
                suffix = "года"
            } else {
                suffix = "лет"
            }
            return "\(dateStr) (\(age) \(suffix))"
        }
        return dateStr
    }
}

struct TrailerVideoDto: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let key: String
    let site: String
    let url: String
    
    init(id: String, name: String, key: String, site: String, url: String) {
        self.id = id
        self.name = name
        self.key = key
        self.site = site
        self.url = url
    }

    var isYouTube: Bool {
        site.lowercased() == "youtube"
    }

    var thumbnailUrl: URL? {
        if isYouTube {
            return URL(string: "https://img.youtube.com/vi/\(key)/hqdefault.jpg")
        }
        return nil
    }

    var maxResThumbnailUrl: URL? {
        if isYouTube {
            return URL(string: "https://img.youtube.com/vi/\(key)/maxresdefault.jpg")
        }
        return nil
    }

    var embedUrl: URL? {
        if isYouTube {
            return URL(string: "https://www.youtube-nocookie.com/embed/\(key)?autoplay=1&playsinline=1&rel=0&modestbranding=1&iv_load_policy=3")
        }
        return URL(string: url)
    }

    var youtubeWebUrl: URL? {
        if isYouTube {
            return URL(string: "https://www.youtube.com/watch?v=\(key)")
        }
        return URL(string: url)
    }

    var youtubeAppUrl: URL? {
        if isYouTube {
            return URL(string: "youtube://watch?v=\(key)")
        }
        return nil
    }

    var typeTag: String {
        let lower = name.lowercased()
        if lower.contains("тизер") || lower.contains("teaser") {
            return "Тизер"
        }
        return "Трейлер"
    }
}

struct MovieCollectionDto: Codable, Identifiable {
    let id: Int?
    let name: String?
    let overview: String?
    let poster: String?
    let backdrop: String?
    let parts: [MediaDto]?
    
    init(id: Int? = nil, name: String? = nil, overview: String? = nil, poster: String? = nil, backdrop: String? = nil, parts: [MediaDto]? = nil) {
        self.id = id
        self.name = name
        self.overview = overview
        self.poster = poster
        self.backdrop = backdrop
        self.parts = parts
    }
}

struct RelatedStudioResponse: Codable {
    let items: [MediaDto]?
    let results: [MediaDto]?
    let label: String?
    let tmdbId: Int?
    let type: String?
    let logo: String?
    let page: Int?
    let totalPages: Int?
    let totalResults: Int?
    let total_pages: Int?
    let total_results: Int?

    init(
        items: [MediaDto]? = nil,
        results: [MediaDto]? = nil,
        label: String? = nil,
        tmdbId: Int? = nil,
        type: String? = nil,
        logo: String? = nil,
        page: Int? = nil,
        totalPages: Int? = nil,
        totalResults: Int? = nil,
        total_pages: Int? = nil,
        total_results: Int? = nil
    ) {
        self.items = items
        self.results = results
        self.label = label
        self.tmdbId = tmdbId
        self.type = type
        self.logo = logo
        self.page = page
        self.totalPages = totalPages ?? total_pages
        self.totalResults = totalResults ?? total_results
        self.total_pages = total_pages ?? totalPages
        self.total_results = total_results ?? totalResults
    }
    
    var brand: StudioBrand? {
        guard let label, !label.isEmpty else { return nil }
        if let tmdbId, tmdbId > 0, let type, type == "movie" || type == "tv" {
            return StudioBrand.fromTMDB(id: tmdbId, name: label, isNetwork: type == "tv", logo: logo)
        }
        return StudioBrand.find(by: label)
    }

    var allItems: [MediaDto] {
        return items ?? results ?? []
    }
}

struct CategorySectionDto: Codable, Identifiable {
    var id: String { section }
    let section: String
    let items: [CategoryItemDto]
}

struct CategoryItemDto: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let slug: String?
    let type: String?
    let backdrop: String?
    let tmdbId: Int?
    let logo: String?

    init(id: String, name: String, slug: String? = nil, type: String? = nil, backdrop: String? = nil, tmdbId: Int? = nil, logo: String? = nil) {
        self.id = id
        self.name = name
        self.slug = slug
        self.type = type
        self.backdrop = backdrop
        self.tmdbId = tmdbId
        self.logo = logo
    }
}

struct StudioBrand: Identifiable, Hashable {
    let id: String
    let name: String
    let slug: String
    let isNetwork: Bool
    let tmdbId: Int?
    let logo: String?
    let aliases: [String]

    init(id: String, name: String, slug: String, isNetwork: Bool, tmdbId: Int? = nil, logo: String? = nil, aliases: [String] = []) {
        self.id = id
        self.name = name
        self.slug = slug
        self.isNetwork = isNetwork
        self.tmdbId = tmdbId
        self.logo = logo
        self.aliases = aliases
    }

    var kind: String { isNetwork ? "network" : "company" }

    // Trust the configured HTTPS gateway, not arbitrary image URLs in metadata.
    static func trustedLogoURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased(), MoviesApi.allKnownGatewayHosts().contains(host),
              url.path.hasPrefix("/api/v1/brand-logos/") || url.path.hasPrefix("/api/v1/images/tmdb/") else { return nil }
        return url
    }

    var logoURL: URL? {
        if let url = Self.trustedLogoURL(logo),
           let tmdbId, url.path == "/api/v1/brand-logos/\(kind)/\(tmdbId)" { return url }
        guard let tmdbId, tmdbId > 0 else { return Self.trustedLogoURL(logo) }
        let base = MoviesApi.activeBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return Self.trustedLogoURL("\(base)/api/v1/brand-logos/\(kind)/\(tmdbId)")
    }

    enum LogoAppearance: String { case dark, light }

    /// Request the theme-aware variant only from the typed brand-logo endpoint.
    /// The version and appearance are part of the image-cache URL identity.
    func logoURL(for appearance: LogoAppearance) -> URL? {
        guard let url = logoURL, let tmdbId, tmdbId > 0,
              url.path == "/api/v1/brand-logos/\(kind)/\(tmdbId)",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return logoURL
        }
        let otherItems = (components.queryItems ?? []).filter { $0.name != "appearance" && $0.name != "v" }
        components.queryItems = otherItems + [
            URLQueryItem(name: "appearance", value: appearance.rawValue),
            URLQueryItem(name: "v", value: "3")
        ]
        return components.url
    }

    var fallbackLogoURL: URL? {
        guard let url = Self.trustedLogoURL(logo), url.path.hasPrefix("/api/v1/images/tmdb/") else { return nil }
        return url == logoURL ? nil : url
    }

    static let all: [StudioBrand] = [
        StudioBrand(id: "marvel", name: "Marvel", slug: "marvel", isNetwork: false, tmdbId: 420, aliases: ["Marvel Studios", "марвел"]),
        StudioBrand(id: "dc", name: "DC", slug: "dc", isNetwork: false, tmdbId: 128064, aliases: ["DC Films", "диси"]),
        StudioBrand(id: "a24", name: "A24", slug: "a24", isNetwork: false, tmdbId: 41077, aliases: []),
        StudioBrand(id: "pixar", name: "Pixar", slug: "pixar", isNetwork: false, tmdbId: 3, aliases: ["Pixar Animation Studios", "пиксар"]),
        StudioBrand(id: "disney", name: "Disney", slug: "disney", isNetwork: false, tmdbId: 2, aliases: ["Walt Disney Pictures", "дисней"]),
        StudioBrand(id: "warner-bros", name: "Warner Bros.", slug: "warner-bros", isNetwork: false, tmdbId: 174, aliases: ["Warner Bros. Pictures", "Warner", "уорнер"]),
        StudioBrand(id: "universal", name: "Universal", slug: "universal", isNetwork: false, tmdbId: 33, aliases: ["Universal Pictures", "юниверсал"]),
        StudioBrand(id: "paramount", name: "Paramount", slug: "paramount", isNetwork: false, tmdbId: 4, aliases: ["Paramount Pictures", "парамаунт"]),
        StudioBrand(id: "20th-century-studios", name: "20th Century", slug: "20th-century-studios", isNetwork: false, tmdbId: 127928, aliases: ["20th Century Studios", "двадцатый век"]),
        StudioBrand(id: "sony-pictures", name: "Sony Pictures", slug: "sony-pictures", isNetwork: false, tmdbId: 34, aliases: ["sony", "сони"]),
        StudioBrand(id: "dreamworks", name: "DreamWorks", slug: "dreamworks", isNetwork: false, tmdbId: 521, aliases: ["DreamWorks Animation", "дримворкс"]),
        StudioBrand(id: "legendary", name: "Legendary Pictures", slug: "legendary", isNetwork: false, tmdbId: 923, aliases: ["Legendary"]),
        StudioBrand(id: "lionsgate", name: "Lionsgate", slug: "lionsgate", isNetwork: false, tmdbId: 1632, aliases: []),
        StudioBrand(id: "lucasfilm", name: "Lucasfilm", slug: "lucasfilm", isNetwork: false, tmdbId: 1, aliases: ["Lucasfilm Ltd."]),
        StudioBrand(id: "new-line-cinema", name: "New Line Cinema", slug: "new-line-cinema", isNetwork: false, tmdbId: 12, aliases: []),
        StudioBrand(id: "illumination", name: "Illumination", slug: "illumination", isNetwork: false, tmdbId: 6704, aliases: []),
        StudioBrand(id: "studio-ghibli", name: "Studio Ghibli", slug: "studio-ghibli", isNetwork: false, tmdbId: 10342, aliases: []),
        StudioBrand(id: "searchlight-pictures", name: "Searchlight Pictures", slug: "searchlight-pictures", isNetwork: false, tmdbId: 127929, aliases: []),
        StudioBrand(id: "blumhouse", name: "Blumhouse", slug: "blumhouse", isNetwork: false, tmdbId: 3172, aliases: ["Blumhouse Productions"]),
        StudioBrand(id: "netflix", name: "Netflix", slug: "netflix", isNetwork: true, tmdbId: 213, aliases: ["нетфликс"]),
        StudioBrand(id: "hbo", name: "HBO", slug: "hbo", isNetwork: true, tmdbId: 49, aliases: ["эйчби"]),
        StudioBrand(id: "apple-tv-plus", name: "Apple TV+", slug: "apple-tv-plus", isNetwork: true, tmdbId: 2552, aliases: ["Apple TV", "apple-tv", "эппл тв"]),
        StudioBrand(id: "prime-video", name: "Prime Video", slug: "prime-video", isNetwork: true, tmdbId: 1024, aliases: ["amazon", "прайм видео"]),
        StudioBrand(id: "cartoon-network", name: "Cartoon Network", slug: "cartoon-network", isNetwork: true, tmdbId: 56, aliases: ["картун нетворк"]),
        StudioBrand(id: "adult-swim", name: "Adult Swim", slug: "adult-swim", isNetwork: true, tmdbId: 80, aliases: ["эдалт свим"]),
        StudioBrand(id: "disney-plus", name: "Disney+", slug: "disney-plus", isNetwork: true, tmdbId: 2739, aliases: []),
        StudioBrand(id: "hbo-max", name: "HBO Max", slug: "hbo-max", isNetwork: true, tmdbId: 3186, aliases: []),
        StudioBrand(id: "hulu", name: "Hulu", slug: "hulu", isNetwork: true, tmdbId: 453, aliases: []),
        StudioBrand(id: "paramount-plus", name: "Paramount+", slug: "paramount-plus", isNetwork: true, tmdbId: 4330, aliases: []),
        StudioBrand(id: "peacock", name: "Peacock", slug: "peacock", isNetwork: true, tmdbId: 3353, aliases: []),
        StudioBrand(id: "crunchyroll", name: "Crunchyroll", slug: "crunchyroll", isNetwork: true, tmdbId: 1112, aliases: []),
    ]

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func find(by nameOrId: String) -> StudioBrand? {
        let clean = normalized(nameOrId)
        guard !clean.isEmpty else { return nil }
        return all.first { brand in
            ([brand.id, brand.slug, brand.name] + brand.aliases).contains { normalized($0) == clean }
        }
    }

    static func find(tmdbId: Int, isNetwork: Bool) -> StudioBrand? {
        all.first { $0.tmdbId == tmdbId && $0.isNetwork == isNetwork }
    }

    static func fromTMDB(id: Int, name: String, isNetwork: Bool, logo: String?) -> StudioBrand {
        let known = find(tmdbId: id, isNetwork: isNetwork)
        let route = known?.id ?? "\(isNetwork ? "network" : "company"):\(id)"
        return StudioBrand(id: route, name: known?.name ?? name, slug: route, isNetwork: isNetwork,
                           tmdbId: id, logo: logo, aliases: known?.aliases ?? [])
    }

    private static func fromCategory(_ item: CategoryItemDto, section: String) -> StudioBrand? {
        let key = normalized(section)
        guard key == "studios" || key == "networks" else { return nil }
        let network = key == "networks"
        // A movie/TV collection is not a company/network. An explicit type must
        // agree with a brand section; absent legacy types still use the section.
        if let type = item.type?.lowercased(),
           type == "movie" || type == "tv",
           (type == "tv") != network { return nil }
        let known = item.tmdbId.flatMap { find(tmdbId: $0, isNetwork: network) }
            ?? (item.tmdbId == nil ? find(by: item.id).flatMap { $0.isNetwork == network ? $0 : nil } : nil)
        let route = known?.id ?? item.tmdbId.flatMap { $0 > 0 ? "\(network ? "network" : "company"):\($0)" : nil } ?? item.id
        guard !route.isEmpty else { return nil }
        return StudioBrand(id: route, name: known?.name ?? item.name, slug: item.slug ?? route, isNetwork: network,
                           tmdbId: item.tmdbId ?? known?.tmdbId, logo: item.logo, aliases: known?.aliases ?? [])
    }

    static func fromCategories(_ sections: [CategorySectionDto]) -> [StudioBrand] {
        var seen = Set<String>()
        return sections.flatMap { section -> [StudioBrand] in
            section.items.compactMap { item -> StudioBrand? in
                guard let brand = fromCategory(item, section: section.section),
                      seen.insert(brand.id).inserted else { return nil }
                return brand
            }
        }
    }

    /// The tier picker also contains non-brand collections. Its stored route is
    /// the original category ID (including legacy aliases), so map by that ID,
    /// and never guess a logo from a generic movie/TV collection.
    static func logosByCollectionID(_ sections: [CategorySectionDto]) -> [String: StudioBrand] {
        var result: [String: StudioBrand] = [:]
        var ambiguous = Set(sections.filter {
            let key = normalized($0.section)
            return key != "studios" && key != "networks"
        }.flatMap { $0.items.map(\.id) })
        for section in sections {
            let key = normalized(section.section)
            guard key == "studios" || key == "networks" else { continue }
            for item in section.items {
                guard !ambiguous.contains(item.id),
                      let brand = fromCategory(item, section: section.section),
                      brand.isNetwork == (key == "networks") else { continue }
                if let existing = result[item.id], existing.id != brand.id {
                    result.removeValue(forKey: item.id)
                    ambiguous.insert(item.id)
                } else {
                    result[item.id] = brand
                }
            }
        }
        return result
    }
}

/// Preserve the displayed attribution name even when its navigation route uses
/// the canonical brand name; duplicate typed identities are one link.
struct StudioBrandReference: Identifiable {
    let brand: StudioBrand
    let title: String
    var id: String { brand.id }

    static func detailLinks(companies: [ProductionCompanyDto], networks: [NetworkDto], fallback: StudioBrand?) -> [StudioBrandReference] {
        let companyLinks = companies.map {
            StudioBrandReference(brand: .fromTMDB(id: $0.id, name: $0.name, isNetwork: false, logo: $0.logo), title: $0.name)
        }
        let networkLinks = networks.map {
            StudioBrandReference(brand: .fromTMDB(id: $0.id, name: $0.name, isNetwork: true, logo: $0.logo), title: $0.name)
        }
        var seen: Set<String> = []
        let links = (companyLinks + networkLinks).filter { seen.insert($0.id).inserted }
        if links.isEmpty, let fallback {
            return [StudioBrandReference(brand: fallback, title: fallback.name)]
        }
        return links
    }
}

// Alpha-aware sample classification; never template colored or mixed-polarity marks.
enum StudioLogoContrast {
    enum Ink: Equatable { case dark, light, mixed }
    static func classify(premultipliedRGBA bytes: [UInt8]) -> Ink {
        guard bytes.count.isMultiple(of: 4) else { return .mixed }
        var found: Ink?
        var transparentPixels = 0
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            let alpha = Int(bytes[offset + 3])
            if alpha < 16 { transparentPixels += 1 }
            guard alpha >= 48 else { continue }
            let rgb = (0..<3).map { Int(bytes[offset + $0]) * 255 / alpha }
            guard let minimum = rgb.min(), let maximum = rgb.max(), maximum - minimum <= 12 else { return .mixed }
            let ink: Ink
            if maximum <= 65 { ink = .dark }
            else if minimum >= 190 { ink = .light }
            else { return .mixed }
            if let found, found != ink { return .mixed }
            found = ink
        }
        guard transparentPixels >= max(1, bytes.count / 4 / 64) else { return .mixed }
        return found ?? .mixed
    }

    /// Details are drawn over cinematic artwork, not a solid system background.
    /// They also see grayscale wordmarks whose shading made the stricter
    /// toolbar classifier return .mixed. Only alpha-backed neutral marks qualify
    /// for contrast tinting; do not recolor a real brand color or opaque plate.
    /// nil means the decoded asset has no meaningful visible ink.
    static func detailInk(premultipliedRGBA bytes: [UInt8]) -> Ink? {
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 4) else { return nil }
        var visible = 0
        var transparent = 0
        var neutral = true
        var lowest = 255
        var highest = 0
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            let alpha = Int(bytes[offset + 3])
            if alpha < 16 { transparent += 1 }
            guard alpha >= 48 else { continue }
            visible += 1
            let r = min(255, Int(bytes[offset]) * 255 / alpha)
            let g = min(255, Int(bytes[offset + 1]) * 255 / alpha)
            let b = min(255, Int(bytes[offset + 2]) * 255 / alpha)
            let lower = min(r, min(g, b))
            let upper = max(r, max(g, b))
            neutral = neutral && upper - lower <= 12
            lowest = min(lowest, lower)
            highest = max(highest, upper)
        }
        let count = bytes.count / 4
        guard visible >= max(1, count / 256) else { return nil }
        guard neutral, transparent >= max(1, count / 64) else { return .mixed }
        if highest <= 170 { return .dark }
        if lowest >= 190 { return .light }
        return .mixed
    }
}

public struct FavoriteDto: Codable, Identifiable {
    public let id: String?
    public let mediaId: String?
    public let type: String?
    public let title: String?
    public let posterUrl: String?
    public let rating: Double?
    public let year: String?
    public let genres: [GenreDto]?
    public let releaseDate: String?

    public init(
        id: String? = nil,
        mediaId: String? = nil,
        type: String? = nil,
        title: String? = nil,
        posterUrl: String? = nil,
        rating: Double? = nil,
        year: String? = nil,
        genres: [GenreDto]? = nil,
        releaseDate: String? = nil
    ) {
        self.id = id
        self.mediaId = mediaId
        self.type = type
        self.title = title
        self.posterUrl = posterUrl
        self.rating = rating
        self.year = year
        self.genres = genres
        self.releaseDate = releaseDate
    }
    
    var artworkIdentifier: String {
        CatalogArtworkIdentity(id: mediaId, type: type)?.requestId
            ?? "favorite|\(type ?? "unknown")|\(mediaId ?? id ?? title ?? "unknown")"
    }

    // Mapping to MediaDto for UI reuse
    func toMediaDto() -> MediaDto {
        return MediaDto(
            originalId: .string(mediaId ?? id ?? artworkIdentifier),
            title: title,
            originalTitle: nil,
            year: year != nil ? .string(year!) : nil,
            releaseDate: releaseDate,
            rating: rating,
            posterUrl: posterUrl,
            description: nil,
            type: type,
            genres: genres,
            externalIds: nil,
            name: title,
            poster_path: posterUrl
        )
    }
}

struct FavoriteCheckDto: Codable {
    let isFavorite: Bool
}

enum VideoQualityPreference: String, CaseIterable, Identifiable, Codable {
    case ask = "Спрашивать каждый раз"
    case auto = "Авто"

    case q1080 = "1080p"
    case q720 = "720p"
    case q480 = "480p"
    case q360 = "360p"
    
    var id: String { self.rawValue }

    var title: String {
        switch self {
        case .ask:
            return "Спрашивать"
        default:
            return rawValue
        }
    }
}

enum MediaStreamSource: String, CaseIterable, Identifiable, Codable {
    case source1 = "source1"
    case source2 = "source2"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .source1: return "Основной"
        case .source2: return "Резервный"
        }
    }

    var settingsTitle: String {
        switch self {
        case .source1: return "Основной"
        case .source2: return "Резервный"
        }
    }

    var shortTitle: String {
        switch self {
        case .source1: return "Осн"
        case .source2: return "Рез"
        }
    }
}

enum CardStyle: String, CaseIterable, Identifiable {
    case classic = "classic"
    case overlay = "overlay"
    
    var id: String { rawValue }
    
    var title: String {
        switch self {
        case .classic: return "Классический"
        case .overlay: return "Инфо внутри постера"
        }
    }
}

enum CardDensity: String, CaseIterable, Identifiable {
    case regular = "regular"
    case compact = "compact"
    
    var id: String { rawValue }
    
    var title: String {
        switch self {
        case .regular: return "Стандартная"
        case .compact: return "Компактная"
        }
    }
}

enum PosterQuality: String, CaseIterable, Identifiable {
    case high = "high"
    case low = "low"
    
    var id: String { rawValue }
    
    var title: String {
        switch self {
        case .high: return "Высокое"
        case .low: return "Низкое"
        }
    }
}

enum AppTheme: String, CaseIterable, Identifiable {
    case system = "system"
    case light = "light"
    case dark = "dark"
    
    var id: String { rawValue }
    
    var title: String {
        switch self {
        case .system: return "Системная"
        case .light: return "Светлая"
        case .dark: return "Тёмная"
        }
    }
    
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

struct SearchFilters: Equatable, Hashable {
    var type: String?
    var order: String?
    var ratingFrom: Double?
    var ratingTo: Double?
    var yearFrom: Int?
    var yearTo: Int?
    var genres: String?
    var countries: String?
    var studio: String?
    var release: String? = nil
    var minVotes: Int? = nil
    
    var selectedGenres: Set<String> {
        get {
            guard let genres, !genres.isEmpty else { return [] }
            return Set(genres.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
        }
        set {
            if newValue.isEmpty {
                genres = nil
            } else {
                genres = newValue.sorted().joined(separator: ",")
            }
        }
    }

    var selectedCountries: Set<String> {
        get {
            guard let countries, !countries.isEmpty else { return [] }
            return Set(countries.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        }
        set {
            if newValue.isEmpty {
                countries = nil
            } else {
                countries = newValue.sorted().joined(separator: ",")
            }
        }
    }

    var isEmpty: Bool {
        return type == nil && order == nil && ratingFrom == nil && ratingTo == nil && yearFrom == nil && yearTo == nil && genres == nil && countries == nil && studio == nil && release == nil && minVotes == nil
    }
}
