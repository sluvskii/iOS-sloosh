import Foundation

/// Numeric movie/TV IDs are different namespaces, not interchangeable aliases.
struct CatalogArtworkIdentity: Hashable {
    let requestId: String
    let mediaType: String?
    let number: String
    let isKinopoisk: Bool

    init?(id: String?, type: String?) {
        guard let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
        var number = id
        var inferredType = type?.lowercased()
        var kp = false
        for prefix in ["tv_", "movie_", "tmdb_", "kp_"] where id.hasPrefix(prefix) {
            number = String(id.dropFirst(prefix.count))
            if prefix == "tv_" { inferredType = "tv" }
            if prefix == "movie_" { inferredType = "movie" }
            kp = prefix == "kp_"
            break
        }
        guard let value = Int(number), value > 0 else { return nil }
        if inferredType == "series" || inferredType == "serial" { inferredType = "tv" }
        if inferredType != "tv" && inferredType != "movie" { inferredType = nil }
        // Never infer a movie from a number with no media type.
        guard kp || inferredType != nil else { return nil }
        self.number = String(value)
        self.mediaType = inferredType
        self.isKinopoisk = kp
        self.requestId = kp ? "kp_\(value)" : "\(inferredType!)_\(value)"
    }

    func matchesOverride(_ item: MediaArtworkOverride, kpId: Int?) -> Bool {
        // Explicit type disagreement wins even if an erroneous alias carries a KP ID.
        let other = CatalogArtworkIdentity(id: item.mediaId, type: item.mediaType)
        if let mediaType, let otherType = other?.mediaType, mediaType != otherType { return false }
        if let kpId, kpId > 0, item.kpId == kpId { return true }
        if isKinopoisk { return item.mediaId == requestId || item.kpId == Int(number) }
        guard let other, !other.isKinopoisk else { return false }
        return other.requestId == requestId
    }

    func acceptsPosterURL(_ url: String) -> Bool {
        // Old numeric-only poster URLs have exactly the same namespace ambiguity
        // as logo proxies. Keep explicit image paths, never guess from a number.
        !url.contains("/api/v1/images/posters/")
    }

    func acceptsLogoURL(_ url: String) -> Bool {
        // These legacy proxies carry only a number. They may already be present
        // in old DTO/disk caches, so merely removing URL generation is not enough.
        !url.contains("/api/v1/images/logos/")
    }
}

/// Keep explicit Kinopoisk identity separate from numeric TMDB identity.
enum CatalogKPIdentityPolicy {
    static func number(_ id: String?) -> Int? {
        guard var raw = id?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if raw.hasPrefix("movie_") { raw = String(raw.dropFirst(6)) }
        else if raw.hasPrefix("tv_") { raw = String(raw.dropFirst(3)) }
        guard raw.hasPrefix("kp_") else { return nil }
        let digits = raw.dropFirst(3)
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(digits), value > 0 else { return nil }
        return value
    }

    /// The fixed server supplies an attested KP ID in both metadata fields.
    /// Old locally cached wrong-number details cannot satisfy this check.
    static func acceptsDetails(requestID: String, detailID: String?, externalKP: Int?, idsKP: Int?) -> Bool {
        guard let requested = number(requestID) else { return true }
        let evidence = [number(detailID), externalKP, idsKP].compactMap { $0 }.filter { $0 > 0 }
        return !evidence.isEmpty && evidence.allSatisfy { $0 == requested }
    }

    static func secondaryRequestID(
        requestID: String, detailID: String?, detailType: String?,
        externalKP: Int?, idsKP: Int?, externalTMDB: Int?, idsTMDB: Int?
    ) -> String {
        guard let kp = number(requestID) else { return requestID }
        let fallback = "kp_\(kp)"
        guard acceptsDetails(requestID: requestID, detailID: detailID, externalKP: externalKP, idsKP: idsKP),
              let detailType, ["movie", "tv", "series", "serial"].contains(detailType.lowercased()) else { return fallback }
        let tmdb = [externalTMDB, idsTMDB].compactMap { $0 }.filter { $0 > 0 }
        guard let first = tmdb.first, tmdb.allSatisfy({ $0 == first }) else { return fallback }
        return String(first)
    }

    static func routeID(_ id: String) -> String {
        number(id).map { "kp_\($0)" } ?? id
    }

    /// Exclude the current title, not a different namespace's equal number.
    static func isSameRelease(requestID: String, catalogID: String, type: String, itemID: String,
                              itemType: String?, itemKP: Int?, itemTMDB: Int?) -> Bool {
        let target = CatalogArtworkIdentity(id: routeID(catalogID), type: type)
        let item = CatalogArtworkIdentity(id: routeID(itemID), type: itemType ?? type)
        if let targetType = target?.mediaType, let itemType = item?.mediaType, targetType != itemType { return false }
        if let kp = number(requestID), number(itemID) == kp || itemKP == kp { return true }
        if let target, let item, target.requestId == item.requestId { return true }
        if let target, !target.isKinopoisk, let itemTMDB, itemTMDB > 0,
           target.mediaType == item?.mediaType, Int(target.number) == itemTMDB { return true }
        return false
    }

    static func relatedCacheKey(type: String, id: String, page: Int) -> String {
        let prefix = number(id) != nil ? "related_kp_v3" : "related_v2"
        return "\(prefix)_\(type)_\(routeID(id))_\(page)"
    }

    static func collectionCacheKey(id: String) -> String {
        let prefix = number(id) != nil ? "movie_col_kp_v2" : "movie_col"
        return "\(prefix)_\(routeID(id))"
    }
}

/// Match only the data routes that the server marks as using verified KP mapping.
/// Do not change numeric/TMDB requests, arbitrary paths or ordinary mirror health.
struct CatalogKPDataContract {
    static let header = "X-Sloosh-KP-Identity"
    static let version = "1"
    static let queryName = "kpContract"
    let requestID: String
    let isDetails: Bool

    init?(endpoint: String, method: String) {
        guard method == "GET" else { return nil }
        let path = endpoint.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard path.count >= 4, path[0] == "api", ["v1", "v2"].contains(path[1]) else { return nil }
        let detail = path.count == 4 && ["movie", "tv", "media"].contains(path[2])
        let images = path.count == 5 && ["movie", "tv", "media"].contains(path[2]) && path[4] == "images"
        let season = path.count == 6 && path[2] == "tv" && path[4] == "season"
        let episode = path.count == 8 && path[2] == "tv" && path[4] == "season" && path[6] == "episode"
        let related = path.count == 7 && path[2] == "media" && ["movie", "tv"].contains(path[3])
            && path[5] == "related" && path[6] == "studio"
        let collection = path.count == 6 && path[2] == "media" && path[3] == "movie" && path[5] == "collection"
        guard detail || images || season || episode || related || collection else { return nil }
        let rawID = path[related || collection ? 4 : 3]
        guard rawID.hasPrefix("kp_"), let kp = CatalogKPIdentityPolicy.number(rawID) else { return nil }
        requestID = "kp_\(kp)"
        isDetails = detail
    }

    /// Missing headers and wrong versions are unverified, not global host failure.
    func acceptsMarker(_ marker: String?) -> Bool { marker == Self.version }
}
