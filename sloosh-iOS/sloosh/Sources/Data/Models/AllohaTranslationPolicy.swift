import Foundation

struct AllohaTranslation: Codable, Hashable, Equatable, Sendable {
    let id: String
    let name: String
    let iframeUrl: String
    /// Pre-resolved direct stream URL. Set for films where multiple dubs share a single
    /// iframe URL — bypasses runtime re-resolution and avoids name-matching ambiguity.
    let streamUrl: String?
}

struct AllohaEpisode: Codable, Hashable, Equatable, Sendable {
    let season: Int
    let episode: Int
    let translations: [AllohaTranslation]
}

struct AllohaSeason: Codable, Hashable, Equatable, Sendable {
    let season: Int
    let episodes: [AllohaEpisode]
}

struct AllohaMovie: Codable, Hashable, Equatable, Sendable {
    let title: String
    let iframeUrl: String
    let translations: [AllohaTranslation]
}

struct AllohaApiResult: Codable, Hashable, Equatable, Sendable {
    let title: String
    let isSerial: Bool
    let movie: AllohaMovie?
    let seasons: [AllohaSeason]
}

extension AllohaApiResult {
    var allTranslationNames: [String] {
        if isSerial {
            // Берём порядок из первого эпизода первого сезона (Alloha возвращает популярные первыми)
            // Затем добавляем любые дополнительные имена из других эпизодов
            // Субтитры исключаются из озвучек и доступны независимо в плеере
            var names: [String] = []
            var seen = Set<String>()
            for season in seasons {
                for episode in season.episodes {
                    for t in episode.translations {
                        let lower = t.name.lowercased()
                        if lower.contains("субтитр") || lower.contains("subtitle") {
                            continue
                        }
                        if seen.insert(t.name).inserted {
                            names.append(t.name)
                        }
                    }
                }
            }
            return names
        } else if let movie = movie {
            return movie.translations.map { $0.name }.filter { name in
                let lower = name.lowercased()
                return !lower.contains("субтитр") && !lower.contains("subtitle")
            }
        }
        return []
    }
}

func injectTranslationId(_ id: String, into urlString: String) -> String {
    guard var comps = URLComponents(string: urlString) else { return urlString }
    var items = comps.queryItems ?? []
    items.removeAll { $0.name == "translation" }
    items.append(URLQueryItem(name: "translation", value: id))
    comps.queryItems = items
    return comps.string ?? urlString
}

func injectSeasonEpisode(season: Int, episode: Int, into urlString: String) -> String {
    guard var comps = URLComponents(string: urlString) else { return urlString }
    var items = comps.queryItems ?? []
    items.removeAll { $0.name == "season" || $0.name == "episode" }
    items.append(URLQueryItem(name: "season", value: String(season)))
    items.append(URLQueryItem(name: "episode", value: String(episode)))
    comps.queryItems = items
    return comps.string ?? urlString
}

private final class BoundedLookupCache<Value>: @unchecked Sendable {
    private struct Entry {
        let value: Value
    }

    private let lock = NSLock()
    private var storage: [String: Entry] = [:]
    private let maxCount: Int

    init(maxCount: Int = 1024) {
        self.maxCount = maxCount
    }

    func value(for key: String, compute: () -> Value) -> Value {
        lock.lock()
        if let cached = storage[key] {
            lock.unlock()
            return cached.value
        }
        lock.unlock()

        let computed = compute()
        lock.lock()
        if storage.count >= maxCount {
            storage.removeAll(keepingCapacity: true)
        }
        storage[key] = Entry(value: computed)
        lock.unlock()
        return computed
    }
}

private enum AllohaTranslationRegex {
    static let codec = try! NSRegularExpression(
        pattern: "(?i)\\b(?:AC3|E-AC3|EAC3|DDP|DD|DTS-HD|DTS|TrueHD|AAC|FLAC|MP3|PCM|LPCM)\\s*(?:5[.]?1|7[.]?1|2[.]?0|51)?(?:\\s*@\\s*\\d+\\s*(?:kbps|kbit|кбит/с|кб/с)?)?"
    )
    static let atBitrate = try! NSRegularExpression(
        pattern: "(?i)@\\s*\\d+\\s*(?:kbps|kbit|кбит/с|кб/с)?"
    )
    static let bitrate = try! NSRegularExpression(
        pattern: "(?i)\\b\\d+\\s*(?:kbps|kbit|кбит/с|кб/с)\\b"
    )
    static let releaseTag = try! NSRegularExpression(
        pattern: "(?i)\\b(?:Blu-ray(?:\\s*CEE)?|BDRip|WEB-DL|HDTV|Line)\\b"
    )
    static let languageParen = try! NSRegularExpression(
        pattern: "(?i)\\((?:Russian|Ukrainian|Kazakh|English|Uzbek|Turkish|Georgian|Japanese|Korean|Chinese|French|German|Spanish|Italian|Finnish|Polish|Portuguese)\\)"
    )
    static let dubWord = try! NSRegularExpression(pattern: "(?i)\\b(?:Movie\\s+Dubbing|Dubbing|DUB)\\b")
    static let mvoWord = try! NSRegularExpression(pattern: "(?i)\\bMVO\\b")
    static let dvoWord = try! NSRegularExpression(pattern: "(?i)\\bDVO\\b")
    static let avoWord = try! NSRegularExpression(pattern: "(?i)\\bAVO\\b")
    static let pmWord = try! NSRegularExpression(pattern: "(?i)\\bПМ\\b")
    static let pdWord = try! NSRegularExpression(pattern: "(?i)\\bПД\\b")
    static let lmWord = try! NSRegularExpression(pattern: "(?i)\\bЛМ\\b")
    static let ldWord = try! NSRegularExpression(pattern: "(?i)\\bЛД\\b")
    static let hdrezkaSt = try! NSRegularExpression(pattern: "(?i)\\bHDrezka\\s+St(?:\\.|\\b)")
    static let whitespace = try! NSRegularExpression(pattern: "\\s+")
    static let engTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])eng(?:\\d*$|[^a-z])")
    static let rusTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])rus(?:\\d*$|[^a-z])")
    static let ukrTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])ukr(?:\\d*$|[^a-z])")
    static let kazTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])kaz(?:\\d*$|[^a-z])")
    static let uzbTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])uzb(?:\\d*$|[^a-z])")
    static let belTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])bel(?:\\d*$|[^a-z])")
    static let geoTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])geo(?:\\d*$|[^a-z])")
    static let turTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])turk?(?:\\d*$|[^a-z])")
    static let fraTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])(?:fra|fre|fr)(?:\\d*$|[.\\s)\\]-]|[^a-z])")
    static let deuTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])(?:deu|ger)(?:\\d*$|[^a-z])")
    static let spaTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])(?:spa|esp)(?:\\d*$|[^a-z])")
    static let itaTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])ita(?:\\d*$|[^a-z])")
    static let finTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])fin\\d*(?:$|[.\\s)\\]-])")
    static let polTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])pol\\d*(?:$|[.\\s)\\]-])")
    static let porTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])por\\d*(?:$|[.\\s)\\]-])")
    static let japTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])(?:jpn|jap)(?:\\d*$|[^a-z])")
    static let korTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])kor(?:\\d*$|[^a-z])")
    static let chiTag = try! NSRegularExpression(pattern: "(?:^|[^a-z])(?:chi|zho)(?:\\d*$|[^a-z])")
    static let placeholderTrack = try! NSRegularExpression(pattern: "(?i)^(?:дорожка|track|audio)\\s*#?\\d+$")
    static let nonDubRole = try! NSRegularExpression(pattern: "(?i)(?:многоголос|двухголос|одноголос|закадр|авторск|\\b(?:mvo|dvo|avo|vo)\\b|проф\\.|люб\\.)")

    static let replacements: [(regex: NSRegularExpression, template: String)] = [
        (codec, ""),
        (atBitrate, ""),
        (bitrate, ""),
        (releaseTag, ""),
        (languageParen, ""),
        (dubWord, "Дубляж"),
        (mvoWord, "Многоголосый"),
        (dvoWord, "Двухголосый"),
        (avoWord, "Авторский"),
        (pmWord, "Проф. многоголосый"),
        (pdWord, "Проф. двухголосый"),
        (lmWord, "Люб. многоголосый"),
        (ldWord, "Люб. двухголосый")
    ]

    static let compiledStudioAliasGroups: [(canonical: String, regexes: [NSRegularExpression])] = {
        studioAliasGroups.map { group in
            let regexes = group.aliases.compactMap { alias in
                let escaped = NSRegularExpression.escapedPattern(for: alias)
                return try? NSRegularExpression(pattern: "(?i)(?:^|[^a-zа-яё0-9])\(escaped)(?:$|[^a-zа-яё0-9])")
            }
            return (group.canonical, regexes)
        }
    }()

    static func replacing(_ regex: NSRegularExpression, in string: String, with template: String) -> String {
        let range = NSRange(location: 0, length: string.utf16.count)
        return regex.stringByReplacingMatches(in: string, options: [], range: range, withTemplate: template)
    }

    static func matches(_ regex: NSRegularExpression, in string: String) -> Bool {
        let range = NSRange(location: 0, length: string.utf16.count)
        return regex.firstMatch(in: string, options: [], range: range) != nil
    }
}

private let normalizedNameCache = BoundedLookupCache<String>(maxCount: 2048)
private let languageTagCache = BoundedLookupCache<String?>(maxCount: 2048)
private let studioIdsCache = BoundedLookupCache<Set<String>>(maxCount: 2048)

func normalizedAllohaTranslationName(_ raw: String?) -> String {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
        return ""
    }

    return normalizedNameCache.value(for: trimmed) {
        var value = trimmed.replacingOccurrences(of: "💬", with: "")
        for rule in AllohaTranslationRegex.replacements {
            value = AllohaTranslationRegex.replacing(rule.regex, in: value, with: rule.template)
        }
        value = value
            .replacingOccurrences(of: "[", with: " ")
            .replacingOccurrences(of: "]", with: " ")
            .replacingOccurrences(of: "(", with: " ")
            .replacingOccurrences(of: ")", with: " ")
            .replacingOccurrences(of: "|", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        while value.hasPrefix("-") || value.hasPrefix(",") || value.hasPrefix("–") || value.hasPrefix("—") {
            value = String(value.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        while value.hasSuffix("-") || value.hasSuffix(",") || value.hasSuffix("–") || value.hasSuffix("—") {
            value = String(value.dropLast()).trimmingCharacters(in: .whitespaces)
        }

        value = AllohaTranslationRegex.replacing(AllohaTranslationRegex.hdrezkaSt, in: value, with: "HDrezka Studio")
        value = AllohaTranslationRegex.replacing(AllohaTranslationRegex.whitespace, in: value, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }
}

func detectLanguageTag(in text: String) -> String? {
    languageTagCache.value(for: text) {
        let lower = text.lowercased()
        if lower.contains("украин") || lower.contains("ukrain") || lower.contains("укр") || lower == "uk" || AllohaTranslationRegex.matches(AllohaTranslationRegex.ukrTag, in: lower) {
            return "ukr"
        }
        if lower.contains("казах") || lower.contains("kazakh") || lower == "kk" || AllohaTranslationRegex.matches(AllohaTranslationRegex.kazTag, in: lower) {
            return "kaz"
        }
        if lower.contains("узбек") || lower.contains("uzbek") || lower.contains("узб") || lower == "uz" || AllohaTranslationRegex.matches(AllohaTranslationRegex.uzbTag, in: lower) {
            return "uzb"
        }
        if lower.contains("белорус") || lower.contains("belarus") || lower == "be" || AllohaTranslationRegex.matches(AllohaTranslationRegex.belTag, in: lower) {
            return "bel"
        }
        if lower.contains("грузин") || lower.contains("georgian") || lower == "ka" || AllohaTranslationRegex.matches(AllohaTranslationRegex.geoTag, in: lower) {
            return "geo"
        }
        if lower.contains("турец") || lower.contains("turkish") || lower == "tr" || AllohaTranslationRegex.matches(AllohaTranslationRegex.turTag, in: lower) {
            return "tur"
        }
        if lower.contains("француз") || lower.contains("франц") || lower.contains("french") || lower.contains("français") || lower.contains("francais") || lower == "fr" || AllohaTranslationRegex.matches(AllohaTranslationRegex.fraTag, in: lower) {
            return "fra"
        }
        if lower.contains("немец") || lower.contains("german") || lower.contains("deutsch") || lower == "de" || AllohaTranslationRegex.matches(AllohaTranslationRegex.deuTag, in: lower) {
            return "deu"
        }
        if lower.contains("испан") || lower.contains("spanish") || lower.contains("español") || lower.contains("espanol") || lower == "es" || AllohaTranslationRegex.matches(AllohaTranslationRegex.spaTag, in: lower) {
            return "spa"
        }
        if lower.contains("итал") || lower.contains("italian") || lower.contains("italiano") || lower == "it" || AllohaTranslationRegex.matches(AllohaTranslationRegex.itaTag, in: lower) {
            return "ita"
        }
        if lower.contains("финск") || lower.contains("finnish") || lower == "fi" || AllohaTranslationRegex.matches(AllohaTranslationRegex.finTag, in: lower) {
            return "fin"
        }
        if lower.contains("польск") || lower.contains("polish") || lower == "pl" || AllohaTranslationRegex.matches(AllohaTranslationRegex.polTag, in: lower) {
            return "pol"
        }
        if lower.contains("португ") || lower.contains("portuguese") || lower == "pt" || AllohaTranslationRegex.matches(AllohaTranslationRegex.porTag, in: lower) {
            return "por"
        }
        if lower.contains("япон") || lower.contains("japan") || lower == "ja" || AllohaTranslationRegex.matches(AllohaTranslationRegex.japTag, in: lower) {
            return "jap"
        }
        if lower.contains("корей") || lower.contains("korean") || lower == "ko" || AllohaTranslationRegex.matches(AllohaTranslationRegex.korTag, in: lower) {
            return "kor"
        }
        if lower.contains("китай") || lower.contains("chinese") || lower == "zh" || AllohaTranslationRegex.matches(AllohaTranslationRegex.chiTag, in: lower) {
            return "chi"
        }
        if lower.contains("оригинал") || lower.contains("original") || lower.contains("english") || lower.contains("английск") || lower == "en" || AllohaTranslationRegex.matches(AllohaTranslationRegex.engTag, in: lower) {
            return "eng"
        }
        if lower.contains("русск") || lower.contains("russian") || lower == "ru" || AllohaTranslationRegex.matches(AllohaTranslationRegex.rusTag, in: lower) || lower.contains("дубл") || lower.contains("дуб") || lower.contains("закадр") || lower.contains("многоголос") || lower.contains("одноголос") || lower.contains("двухголос") {
            return "rus"
        }
        return nil
    }
}

/// Проверяет, является ли название технической заглушкой ("delete", "Дорожка N", пустая строка)
func isPlaceholderAudioTrackName(_ name: String?) -> Bool {
    guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) else {
        return true
    }
    if trimmed.isEmpty {
        return true
    }
    let lower = trimmed.lowercased()
    if lower == "delete" || lower == "deleted" || lower == "del" || lower == "removed" || lower == "none" || lower == "null" || lower == "undefined" {
        return true
    }
    return AllohaTranslationRegex.matches(AllohaTranslationRegex.placeholderTrack, in: lower)
}

/// Возвращает список озвучек без технических заглушек ("delete", "Дорожка N"), если есть хотя бы одна живая дорожка.
func filteredDisplayVoiceovers(from voices: [String]) -> [String] {
    let realVoices = voices.filter { !isPlaceholderAudioTrackName($0) }
    return realVoices.isEmpty ? voices : realVoices
}

/// Проверяет, относится ли название дорожки к оригиналу / английскому языку
func isOriginalOrEnglishTranslation(_ name: String?) -> Bool {
    guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
        return false
    }
    let lower = name.lowercased()
    if lower.contains("дубл") || lower.contains("дуб") || lower.contains("русск") || lower.contains("полное дублирование") {
        return false
    }
    if lower == "en" || lower == "eng" || lower == "оригинал" || lower == "original" {
        return true
    }
    if lower.contains("оригинал") || lower.contains("original") || lower.contains("english") || lower.contains("английск") {
        return true
    }
    return detectLanguageTag(in: name) == "eng"
}

/// Проверяет, является ли дорожка русской (дубляж, закадровый перевод или студийный)
func isRussianTranslation(_ name: String?) -> Bool {
    guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
        return false
    }
    if isPlaceholderAudioTrackName(name) || isOriginalOrEnglishTranslation(name) {
        return false
    }
    let tag = detectLanguageTag(in: name)
    if let tag, tag != "rus" {
        return false
    }
    return true
}

/// Вычисляет ранжирование озвучки для правильной сортировки (меньше число = выше приоритет для зрителя)
func translationRank(_ name: String) -> Int {
    let lower = name.lowercased()
    let lang = detectLanguageTag(in: name)

    if let lang, lang != "rus" && lang != "eng" {
        return 80
    }
    if lower.contains("субтитр") || lower.contains("subtitle") {
        return 70
    }
    if isOriginalOrEnglishTranslation(name) {
        return 90
    }
    if lower.contains("дубл") || lower.contains("дуб") || lower.contains("полное дублирование") {
        return 10
    }
    let topStudios = ["пифагор", "невафильм", "red head sound", "rhs", "flarrow"]
    if topStudios.contains(where: { lower.contains($0) }) {
        return 20
    }
    let proKeywords = ["профессиональн", "проф", "многоголос", "hdrezka", "lostfilm", "кубик в кубе"]
    if proKeywords.contains(where: { lower.contains($0) }) {
        return 30
    }
    return 40
}

func isTranslationNoiseWord(_ word: String) -> Bool {
    let noise: Set<String> = [
        "studio", "студия", "дубляж", "дублированный", "дублирование", "полное",
        "многоголосый", "двухголосый", "одноголосый", "авторский", "закадровый", "озвучка",
        "профессиональный", "проф", "любительский", "люб", "production", "films", "film",
        "team", "voice", "line", "перевод", "голос", "звук", "чистый", "версия", "театральная",
        "расширенная", "режиссерская", "режиссёрская", "рус", "укр", "русский", "russian",
        "украинский", "ukrainian", "полный", "оригинал", "original", "english", "eng",
        "dub", "dubbing"
    ]
    return noise.contains(word.lowercased())
}

private let studioAliasGroups: [(canonical: String, aliases: [String])] = [
    ("redheadsound", ["red head sound", "rhs", "рхс", "redheadsound"]),
    ("flarrow", ["flarrow films", "flarrow"]),
    ("lostfilm", ["lostfilm", "лостфильм"]),
    ("tvshows", ["tvshows", "tv shows", "твшоус"]),
    ("newstudio", ["newstudio", "new studio", "ньюстудио"]),
    ("newcomers", ["newcomers"]),
    ("alexfilm", ["alexfilm"]),
    ("kubik", ["кубик в кубе", "кубик", "kubik v kube", "kubik3"]),
    ("hdrezka", ["hdrezka studio", "hdrezka st", "hdrezka", "rezka", "хдрезка", "резка"]),
    ("baibako", ["baibako", "байбако"]),
    ("jaskier", ["jaskier", "жаскир", "яскейр", "яскьер"]),
    ("novamedia", ["novamedia", "новамедиа"]),
    ("amedia", ["amedia", "амедиа"]),
    ("vsi", ["vsi"]),
    ("ironvoice", ["iron voice"]),
    ("kuraj", ["кураж бамбей", "кураж-бамбей", "кураж"]),
    ("kravec", ["кравец-рекордз", "кравец"]),
    ("focus", ["focusstudio"]),
    ("pifagor", ["пифагор"]),
    ("nevafilm", ["невафильм"]),
    ("uateam", ["uateam"]),
    ("nezupyniai", ["незупиняйпродакшн"]),
    ("ams", ["ams"]),
    ("fox", ["fox"]),
    ("omskbird", ["omskbird"]),
    ("novafilm", ["novafilm"]),
    ("rentv", ["рен-тв", "рен тв"]),
    ("moviedalen", ["moviedalen", "movie dalen", "мувидален"]),
    ("levitation", ["le-vitation", "levitation", "le vitation", "левитация"]),
    ("coldfilm", ["coldfilm", "колдфильм"]),
    ("rudub", ["rudub", "рудаб"]),
    ("dms", ["dragon money studio", "dms"]),
    ("leproduction", ["le-production", "leproduction", "le production", "лепродакшн"]),
    ("ledoyen", ["ledoyen", "le doyen"]),
    ("viruseproject", ["viruseproject", "virusproject", "вируспроджект", "вирус проджект"]),
    ("gear33", ["gear33", "gear 33"]),
    ("ozz", ["ozz tv", "ozz", "озз"]),
    ("kirillitsa", ["кириллица", "kirillitsa"]),
    ("octopus", ["octopus", "октопус"]),
    ("greentea", ["greentea", "green tea"]),
    ("softbox", ["softbox", "софтбокс"]),
    ("steponee", ["steponee", "степони"]),
    ("ultradox", ["ultradox", "ультрадокс"]),
    ("kerob", ["kerob", "кероб"]),
    ("anilibria", ["anilibria", "анилибрия"]),
    ("anidub", ["anidub", "анидаб"]),
    ("studioband", ["студийная банда", "studioband", "studio band"]),
    ("mosfilm", ["мосфильм", "mosfilm"]),
    ("lenfilm", ["ленфильм", "lenfilm"]),
    ("ozvuchim", ["озвучим"]),
    ("winmedia", ["winmedia", "win media", "винмедиа"]),
    ("produblyazh", ["продубляж", "produblyazh"]),
    ("reddiamond", ["red diamond", "ред даймонд"]),
    ("soundfilm", ["soundfilm", "sound film"]),
    ("dublik", ["dublik", "дублик"]),
    ("videofilm", ["videofilm", "видеофильм"]),
    ("linefilm", ["linefilm", "line film"])
]

private func canonicalStudioIds(in text: String) -> Set<String> {
    let lower = text.lowercased()
    return studioIdsCache.value(for: lower) {
        var matched = Set<String>()
        let range = NSRange(lower.startIndex..., in: lower)
        for group in AllohaTranslationRegex.compiledStudioAliasGroups {
            for regex in group.regexes {
                if regex.firstMatch(in: lower, range: range) != nil {
                    matched.insert(group.canonical)
                    break
                }
            }
        }
        return matched
    }
}

private func distinctiveTranslationTokens(in text: String) -> [String] {
    text.lowercased()
        .replacingOccurrences(of: "ё", with: "е")
        .components(separatedBy: CharacterSet.alphanumerics.inverted)
        .filter { $0.count >= 4 && !isTranslationNoiseWord($0) }
}

func allohaTranslationNamesMatch(_ lhs: String?, _ rhs: String?, exactOnly: Bool = false) -> Bool {
    guard let lhsRaw = lhs?.trimmingCharacters(in: .whitespacesAndNewlines), !lhsRaw.isEmpty,
          let rhsRaw = rhs?.trimmingCharacters(in: .whitespacesAndNewlines), !rhsRaw.isEmpty else {
        return false
    }

    if lhsRaw == rhsRaw {
        return true
    }

    let left = normalizedAllohaTranslationName(lhsRaw).lowercased().replacingOccurrences(of: "ё", with: "е")
    let right = normalizedAllohaTranslationName(rhsRaw).lowercased().replacingOccurrences(of: "ё", with: "е")

    // Subtitles must never match audio voiceovers
    let leftIsSub = left.contains("субтитр") || left.contains("subtitle")
    let rightIsSub = right.contains("субтитр") || right.contains("subtitle")
    if leftIsSub != rightIsSub {
        return false
    }

    if left == right {
        return true
    }

    let leftStudios = canonicalStudioIds(in: left)
    let rightStudios = canonicalStudioIds(in: right)

    // Strict language mismatch check on raw strings
    let langLeft = detectLanguageTag(in: lhsRaw)
    let langRight = detectLanguageTag(in: rhsRaw)

    if let langLeft, langLeft != "rus", langRight != langLeft {
        return false
    }
    if let langRight, langRight != "rus", langLeft != langRight {
        return false
    }
    if let langLeft, let langRight, langLeft != langRight {
        return false
    }

    if exactOnly {
        return false
    }

    // Both mention distinct studios: require canonical alias intersection (e.g. RHS == Red Head Sound, Novamedia != Amedia)
    if !leftStudios.isEmpty && !rightStudios.isEmpty {
        if leftStudios.isDisjoint(with: rightStudios) {
            return false
        }
        if left.contains("дубл") != right.contains("дубл") {
            return false
        }
        return true
    }

    if leftStudios.isEmpty != rightStudios.isEmpty {
        return false
    }

    // Generic same non-Russian regional language (only when no competing studio names exist)
    if let langLeft, let langRight, langLeft == langRight && langLeft != "rus" {
        let leftWords = Set(distinctiveTranslationTokens(in: left))
        let rightWords = Set(distinctiveTranslationTokens(in: right))
        if leftWords.isEmpty || rightWords.isEmpty {
            return true
        }
        return !leftWords.isDisjoint(with: rightWords)
    }

    let isOriginalOrEnglish: (String) -> Bool = { name in
        isOriginalOrEnglishTranslation(name)
    }
    if isOriginalOrEnglish(left) && isOriginalOrEnglish(right) {
        return true
    }

    // Handle Dubbing vs Voiceover:
    // Generic studio-less dubbing ("Дублированный", "(Russian) Movie Dubbing") matches generic dubbing only;
    // studio-branded dubs (even unlisted ones like "Дубляж WinMedia" or "Дубляж Продубляж") must NOT match
    // generic "Дублированный" or a different studio's dub.
    let leftHasDub = left.contains("дубл")
    let rightHasDub = right.contains("дубл")
    if leftHasDub && rightHasDub {
        if let langLeft, let langRight, langLeft != langRight {
            return false
        }
        let leftWords = Set(distinctiveTranslationTokens(in: left))
        let rightWords = Set(distinctiveTranslationTokens(in: right))
        if leftWords.isEmpty && rightWords.isEmpty {
            return true
        }
        if leftWords.isEmpty != rightWords.isEmpty {
            return false
        }
        return !leftWords.isDisjoint(with: rightWords)
    }

    // Generic Russian track label ("Russian", "Русский", "ru", "rus") matches generic studio-less Russian dubbing only
    let isGenericRussian: (String) -> Bool = { name in
        let n = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return n == "русский" || n == "russian" || n == "rus" || n == "ru" || n == "рус" || n == "русская"
    }
    let isGenericRussianDub: (String) -> Bool = { name in
        let n = name.lowercased()
        let hasDub = (n.contains("дубл") || n.contains("дуб") || n.contains("полное дублирование")) && !n.contains("укр")
        return hasDub && canonicalStudioIds(in: n).isEmpty && distinctiveTranslationTokens(in: n).isEmpty
    }
    if (isGenericRussian(left) && isGenericRussianDub(right)) ||
       (isGenericRussian(right) && isGenericRussianDub(left)) {
        return true
    }

    let leftWords = Set(distinctiveTranslationTokens(in: left))
    let rightWords = Set(distinctiveTranslationTokens(in: right))
    if !leftWords.isEmpty && !rightWords.isEmpty {
        return !leftWords.isDisjoint(with: rightWords)
    }

    return false
}

/// Проверяет, содержит ли название явный не-дубляжный маркер роли (MVO/DVO/AVO/VO/закадр/многоголосый/etc.)
func hasExplicitNonDubRole(_ raw: String?) -> Bool {
    guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
        return false
    }
    let norm = normalizedAllohaTranslationName(raw).lowercased()
    return AllohaTranslationRegex.matches(AllohaTranslationRegex.nonDubRole, in: norm)
}

/// Вычисляет оценку совпадения двух названий озвучки (> 0 означает совпадение)
func voiceoverMatchScore(
    _ lhs: String?,
    _ rhs: String?,
    allowBareStudioToDubFallback: Bool = false
) -> Int {
    guard let lhsRaw = lhs?.trimmingCharacters(in: .whitespacesAndNewlines), !lhsRaw.isEmpty,
          let rhsRaw = rhs?.trimmingCharacters(in: .whitespacesAndNewlines), !rhsRaw.isEmpty else {
        return 0
    }
    if lhsRaw == rhsRaw {
        return 1000
    }

    let left = normalizedAllohaTranslationName(lhsRaw).lowercased().replacingOccurrences(of: "ё", with: "е")
    let right = normalizedAllohaTranslationName(rhsRaw).lowercased().replacingOccurrences(of: "ё", with: "е")
    let leftIsSub = left.contains("субтитр") || left.contains("subtitle")
    let rightIsSub = right.contains("субтитр") || right.contains("subtitle")
    if leftIsSub != rightIsSub {
        return 0
    }
    if left == right {
        return 950
    }
    if allohaTranslationNamesMatch(lhsRaw, rhsRaw, exactOnly: false) {
        return 800
    }

    if allowBareStudioToDubFallback {
        let langLeft = detectLanguageTag(in: lhsRaw)
        let langRight = detectLanguageTag(in: rhsRaw)
        let langCompatible = (langLeft == nil || langLeft == "rus") && (langRight == nil || langRight == "rus")
            || (langLeft != nil && langLeft == langRight)
        guard langCompatible else { return 0 }

        let leftStudios = canonicalStudioIds(in: left)
        let rightStudios = canonicalStudioIds(in: right)
        if !leftStudios.isEmpty && !rightStudios.isEmpty && !leftStudios.isDisjoint(with: rightStudios) {
            let leftDub = left.contains("дубл")
            let rightDub = right.contains("дубл")
            if leftDub != rightDub {
                // Разрешаем сопоставление «Студия» <-> «Дубляж Студия», только если голая студия не помечена как MVO/DVO/AVO/закадр
                if (leftDub && !hasExplicitNonDubRole(rhsRaw)) || (rightDub && !hasExplicitNonDubRole(lhsRaw)) {
                    return 500
                }
            }
        }
    }

    return 0
}

/// Находит наиболее подходящий вариант аудиодорожки из audioVariants для заданной целевой озвучки
func findMatchingAudioVariant(
    in audioVariants: [[String: Any]],
    for targetVoice: String?,
    isDedicatedIframe: Bool = false
) -> [String: Any]? {
    guard !audioVariants.isEmpty else { return nil }
    guard let target = targetVoice?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty else {
        if let rus = audioVariants.first(where: {
            guard let url = $0["url"] as? String, !url.isEmpty else { return false }
            return isRussianTranslation($0["title"] as? String)
        }) {
            return rus
        }
        return audioVariants.first(where: { (($0["url"] as? String) ?? "").isEmpty == false })
    }

    // 1. Exact match by title
    if let match = audioVariants.first(where: { allohaTranslationNamesMatch($0["title"] as? String, target, exactOnly: true) }) {
        return match
    }

    // 2. Strict fuzzy / studio alias match
    if let match = audioVariants.first(where: { allohaTranslationNamesMatch($0["title"] as? String, target, exactOnly: false) }) {
        return match
    }

    // 3. Cross-source bare-studio <-> explicit-dub match (e.g. "Red Head Sound" <-> "(Russian) Dub (RHS)")
    if let match = audioVariants.max(by: {
        voiceoverMatchScore($0["title"] as? String, target, allowBareStudioToDubFallback: true) <
            voiceoverMatchScore($1["title"] as? String, target, allowBareStudioToDubFallback: true)
    }), voiceoverMatchScore(match["title"] as? String, target, allowBareStudioToDubFallback: true) >= 500 {
        return match
    }

    // 4. Whole-word author/studio token match before generic language fallback
    let targetWords = Set(distinctiveTranslationTokens(in: target))
    if !targetWords.isEmpty {
        let targetWantsDub = normalizedAllohaTranslationName(target).lowercased().contains("дубл")
        let tokenMatches = audioVariants.filter {
            let title = ($0["title"] as? String) ?? ""
            return !targetWords.isDisjoint(with: Set(distinctiveTranslationTokens(in: title)))
        }
        if let roleMatched = tokenMatches.first(where: {
            let titleNorm = normalizedAllohaTranslationName($0["title"] as? String).lowercased()
            return targetWantsDub ? titleNorm.contains("дубл") : !titleNorm.contains("дубл")
        }) {
            return roleMatched
        }
        if let firstTokenMatch = tokenMatches.first {
            return firstTokenMatch
        }
    }

    // 5. Generic language / theatrical dub match only when target does not ask for a specific (known or unlisted) studio
    let targetStudios = canonicalStudioIds(in: target)
    let targetClean = normalizedAllohaTranslationName(target).lowercased()
    let targetHasDistinctiveStudio = !targetStudios.isEmpty || !distinctiveTranslationTokens(in: targetClean).isEmpty
    if !targetHasDistinctiveStudio, let targetLang = detectLanguageTag(in: target) {
        if targetLang == "rus" && targetClean.contains("дубл") {
            let theatricalStudios: Set<String> = ["moviedalen", "pifagor", "nevafilm", "mosfilm", "lenfilm"]
            let dubCandidates = audioVariants.filter {
                let title = ($0["title"] as? String) ?? ""
                let norm = normalizedAllohaTranslationName(title).lowercased()
                return detectLanguageTag(in: title) == "rus" && norm.contains("дубл")
            }
            if let genericDub = dubCandidates.first(where: {
                let title = ($0["title"] as? String) ?? ""
                let norm = normalizedAllohaTranslationName(title).lowercased()
                return canonicalStudioIds(in: norm).isEmpty && distinctiveTranslationTokens(in: norm).isEmpty
            }) {
                return genericDub
            }
            if let defaultDub = dubCandidates.first(where: { ($0["isDefault"] as? Bool) == true }) {
                return defaultDub
            }
            if let theatrical = dubCandidates.first(where: {
                let studios = canonicalStudioIds(in: ($0["title"] as? String) ?? "")
                return !studios.isDisjoint(with: theatricalStudios)
            }) {
                return theatrical
            }
            if let firstDub = dubCandidates.first {
                return firstDub
            }
        }
        if let match = audioVariants.first(where: {
            guard let title = $0["title"] as? String else { return false }
            return detectLanguageTag(in: title) == targetLang
        }) {
            return match
        }
    }

    if isDedicatedIframe {
        return nil
    }

    let isGenericTarget = targetClean.isEmpty || targetClean == "дубляж" || targetClean == "дублированный" || targetClean == "русский" || targetClean == "многоголосый"
    let targetIsRussian = isRussianTranslation(target)
    let targetIsOriginal = isOriginalOrEnglishTranslation(target)

    if isGenericTarget && targetIsRussian && audioVariants.count > 1 {
        if let rusVariant = audioVariants.first(where: {
            let t = ($0["title"] as? String) ?? ""
            return isRussianTranslation(t)
        }) {
            return rusVariant
        }
        let v0Title = (audioVariants[0]["title"] as? String) ?? ""
        if isOriginalOrEnglishTranslation(v0Title) {
            return audioVariants[1]
        }
    } else if targetIsOriginal && audioVariants.count > 1 {
        if let engVariant = audioVariants.first(where: {
            let t = ($0["title"] as? String) ?? ""
            return isOriginalOrEnglishTranslation(t)
        }) {
            return engVariant
        }
    }

    return nil
}

/// Адаптивная таблица предпочтений пользователя по студиям озвучки (затухающие баллы за явные выборы).
enum VoiceoverAffinityStore {
    private static let storageKey = "sloosh_voiceover_studio_affinity"
    private static let decayFactor: Double = 0.92
    private static let maxEntries: Int = 24
    static let minimumAutoSelectScore: Double = 1.2

    static func canonicalStudioKey(for rawName: String?) -> String? {
        guard let rawName, !isPlaceholderAudioTrackName(rawName), !isOriginalOrEnglishTranslation(rawName) else {
            return nil
        }
        let norm = normalizedAllohaTranslationName(rawName).lowercased().replacingOccurrences(of: "ё", with: "е")
        if let studio = canonicalStudioIds(in: norm).sorted().first {
            return "studio:\(studio)"
        }
        let tokens = distinctiveTranslationTokens(in: norm)
        guard !tokens.isEmpty else { return nil }
        return "tok:\(tokens.prefix(3).joined(separator: "_"))"
    }

    static func recordSelection(_ voiceoverName: String?, userDefaults: UserDefaults? = .standard) {
        guard let userDefaults, let key = canonicalStudioKey(for: voiceoverName) else { return }
        var map = (userDefaults.dictionary(forKey: storageKey) as? [String: Double]) ?? [:]
        for (existingKey, score) in map {
            let decayed = score * decayFactor
            if decayed < 0.05 {
                map.removeValue(forKey: existingKey)
            } else {
                map[existingKey] = decayed
            }
        }
        map[key] = (map[key] ?? 0) + 1.0
        if map.count > maxEntries {
            let trimmed = map.sorted { $0.value > $1.value }.prefix(maxEntries)
            map = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        userDefaults.set(map, forKey: storageKey)
    }

    static func score(for translationName: String?, userDefaults: UserDefaults? = .standard) -> Double {
        guard let userDefaults, let key = canonicalStudioKey(for: translationName) else { return 0 }
        let map = userDefaults.dictionary(forKey: storageKey) as? [String: Double]
        return map?[key] ?? 0
    }
}

/// Проверяет, является ли название общей обезличенной меткой дубляжа (без конкретной студии).
func isGenericDubbingName(_ name: String) -> Bool {
    let norm = normalizedAllohaTranslationName(name)
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: "ё", with: "е")
    if norm.isEmpty { return false }
    if !canonicalStudioIds(in: norm).isEmpty { return false }
    if norm == "дубляж"
        || norm == "полное дублирование"
        || norm == "русский дубляж"
        || norm == "официальный дубляж"
        || norm == "официальное дублирование"
        || norm == "русское дублирование"
        || norm == "дублированный"
        || norm == "дублирование"
        || norm == "полный дубляж"
        || norm == "russian dubbing"
        || norm == "russian movie dubbing"
        || norm == "movie dubbing"
        || norm == "dubbing"
        || norm == "dub"
    {
        return true
    }
    return false
}

/// Выбирает наиболее подходящую озвучку для пользователя, учитывая историю тайтла,
/// кросс-источниковый перенос студии, глобальный выбор, изученные предпочтения, рейтинг сообщества и русский дубляж.
func bestTranslation(
    in translations: [AllohaTranslation],
    preferredName: String?,
    crossSourcePreferredName: String? = nil,
    affinityDefaults: UserDefaults? = .standard,
    communityPopularVoices: [String] = []
) -> AllohaTranslation? {
    guard !translations.isEmpty else { return nil }

    let nonPlaceholder = translations.filter { !isPlaceholderAudioTrackName($0.name) }
    let pool = nonPlaceholder.isEmpty ? translations : nonPlaceholder

    func bestMatch(for target: String?) -> AllohaTranslation? {
        guard let target = target?.trimmingCharacters(in: .whitespacesAndNewlines),
              !target.isEmpty,
              !isPlaceholderAudioTrackName(target) else {
            return nil
        }
        if let exact = pool.first(where: { allohaTranslationNamesMatch($0.name, target, exactOnly: true) }) {
            return exact
        }
        if let strict = pool.first(where: { allohaTranslationNamesMatch($0.name, target, exactOnly: false) }) {
            return strict
        }
        if let cross = pool.max(by: {
            voiceoverMatchScore($0.name, target, allowBareStudioToDubFallback: true) <
                voiceoverMatchScore($1.name, target, allowBareStudioToDubFallback: true)
        }), voiceoverMatchScore(cross.name, target, allowBareStudioToDubFallback: true) >= 500 {
            return cross
        }
        return nil
    }

    if let match = bestMatch(for: preferredName) {
        return match
    }

    if let match = bestMatch(for: crossSourcePreferredName) {
        return match
    }

    // Пользовательская адаптация: любимая студия из прошлых просмотров (порог >= 1.2 баллов)
    if let favoriteByAffinity = pool
        .filter({ isRussianTranslation($0.name) })
        .compactMap({ t -> (AllohaTranslation, Double)? in
            let s = VoiceoverAffinityStore.score(for: t.name, userDefaults: affinityDefaults)
            return s >= VoiceoverAffinityStore.minimumAutoSelectScore ? (t, s) : nil
        })
        .max(by: { $0.1 < $1.1 })?.0 {
        return favoriteByAffinity
    }

    // Автовыбор популярной озвучки по выбору других пользователей на сервере
    for communityVoice in communityPopularVoices {
        if let communityMatch = bestMatch(for: communityVoice) {
            return communityMatch
        }
    }

    let defaults = affinityDefaults ?? UserDefaults.standard
    for globalKey in ["sloosh_last_voiceover_global", "alloha_last_translation_name", "collaps_last_translation_name"] {
        if let global = defaults.string(forKey: globalKey),
           !isOriginalOrEnglishTranslation(global),
           !isPlaceholderAudioTrackName(global) {
            // Если на сервере уже есть популярный выбор сообщества, старый обезличенный "Дубляж" не должен его перекрывать
            if isGenericDubbingName(global) && !communityPopularVoices.isEmpty {
                continue
            }
            if let match = bestMatch(for: global) {
                return match
            }
        }
    }

    if let dubMatch = pool.first(where: {
        let n = $0.name.lowercased()
        let tag = detectLanguageTag(in: $0.name)
        return (n.contains("дубл") || n.contains("дуб") || n.contains("полное дублирование")) &&
               (tag == nil || tag == "rus") &&
               !isOriginalOrEnglishTranslation($0.name)
    }) {
        return dubMatch
    }

    let topStudios = ["пифагор", "невафильм", "moviedalen", "red head sound", "rhs", "flarrow"]
    if let studioMatch = pool.first(where: { t in
        let n = t.name.lowercased()
        return topStudios.contains(where: { n.contains($0) }) && isRussianTranslation(t.name)
    }) {
        return studioMatch
    }

    let proKeywords = ["профессиональн", "проф", "многоголос", "hdrezka", "lostfilm", "кубик в кубе", "tvshows", "jaskier", "alexfilm"]
    if let proMatch = pool.first(where: { t in
        let n = t.name.lowercased()
        return proKeywords.contains(where: { n.contains($0) }) && isRussianTranslation(t.name)
    }) {
        return proMatch
    }

    if let anyRus = pool.first(where: { isRussianTranslation($0.name) }) {
        return anyRus
    }

    return pool.first ?? translations.first
}

/// Precomputed O(1) lookup index for voiceover availability across all seasons and episodes.
struct AllohaSourceAvailabilityIndex: Sendable {
    struct ExactKey: Hashable, Sendable {
        let normalized: String
        let isSubtitle: Bool
    }

    let isSerial: Bool
    let sortedNames: [String]
    let sortedSeasons: [Int]
    let episodesBySeason: [Int: [Int]]
    let episodeMap: [Int: [Int: AllohaEpisode]]
    let movieNames: Set<String>
    let exactNamesByEpisode: [Int: [Int: Set<String>]]
    let exactNamesBySeason: [Int: Set<String>]
    let fuzzyNamesByEpisode: [Int: [Int: Set<String>]]
    let fuzzyNamesBySeason: [Int: Set<String>]

    private let knownNamesSet: Set<String>

    private static func isSubtitleName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("субтитр") || lower.contains("subtitle")
    }

    private static func exactKey(for raw: String) -> ExactKey {
        let norm = normalizedAllohaTranslationName(raw)
            .lowercased()
            .replacingOccurrences(of: "ё", with: "е")
        return ExactKey(
            normalized: norm,
            isSubtitle: norm.contains("субтитр") || norm.contains("subtitle")
        )
    }

    init(result: AllohaApiResult, effectiveIsSerial: Bool) {
        self.isSerial = effectiveIsSerial

        if effectiveIsSerial {
            var allNames = Set<String>()
            var sEpisodes: [Int: [Int]] = [:]
            var epObjMap: [Int: [Int: AllohaEpisode]] = [:]
            sEpisodes.reserveCapacity(result.seasons.count)
            epObjMap.reserveCapacity(result.seasons.count)

            for season in result.seasons {
                var epNums: [Int] = []
                epNums.reserveCapacity(season.episodes.count)
                var seasonEpMap: [Int: AllohaEpisode] = [:]
                seasonEpMap.reserveCapacity(season.episodes.count)

                for ep in season.episodes {
                    epNums.append(ep.episode)
                    seasonEpMap[ep.episode] = ep
                    for t in ep.translations {
                        allNames.insert(t.name)
                    }
                }
                epNums.sort()
                sEpisodes[season.season] = epNums
                epObjMap[season.season] = seasonEpMap
            }

            let nonPlaceholder = allNames.filter { !Self.isSubtitleName($0) && !isPlaceholderAudioTrackName($0) }
            let nonSubNames = nonPlaceholder.isEmpty ? allNames.filter { !Self.isSubtitleName($0) } : nonPlaceholder
            let useOriginalFallback = nonSubNames.isEmpty
            let effectiveNames = useOriginalFallback
                ? allNames.map { Self.isSubtitleName($0) ? "Оригинал" : $0 }
                : Array(nonSubNames)
            let sorted = Array(Set(effectiveNames)).sorted()

            var exactGroups: [ExactKey: Set<String>] = [:]
            exactGroups.reserveCapacity(sorted.count)
            var representatives: [(key: ExactKey, sample: String)] = []
            representatives.reserveCapacity(sorted.count)

            for name in sorted {
                let key = Self.exactKey(for: name)
                if exactGroups[key] == nil {
                    representatives.append((key, name))
                }
                exactGroups[key, default: []].insert(name)
            }

            var fuzzyGroups: [ExactKey: Set<String>] = [:]
            fuzzyGroups.reserveCapacity(representatives.count)
            for i in 0..<representatives.count {
                let repA = representatives[i]
                for j in i..<representatives.count {
                    let repB = representatives[j]
                    if i == j || allohaTranslationNamesMatch(repA.sample, repB.sample, exactOnly: false) {
                        if let groupB = exactGroups[repB.key] {
                            fuzzyGroups[repA.key, default: []].formUnion(groupB)
                        }
                        if i != j, let groupA = exactGroups[repA.key] {
                            fuzzyGroups[repB.key, default: []].formUnion(groupA)
                        }
                    }
                }
            }

            var exactEpMap: [Int: [Int: Set<String>]] = [:]
            var fuzzyEpMap: [Int: [Int: Set<String>]] = [:]
            var exactSeasonMap: [Int: Set<String>] = [:]
            var fuzzySeasonMap: [Int: Set<String>] = [:]
            exactEpMap.reserveCapacity(result.seasons.count)
            fuzzyEpMap.reserveCapacity(result.seasons.count)
            exactSeasonMap.reserveCapacity(result.seasons.count)
            fuzzySeasonMap.reserveCapacity(result.seasons.count)

            for season in result.seasons {
                var sExact: [Int: Set<String>] = [:]
                var sFuzzy: [Int: Set<String>] = [:]
                sExact.reserveCapacity(season.episodes.count)
                sFuzzy.reserveCapacity(season.episodes.count)
                var seasonMatchedExact = Set<String>()
                var seasonMatchedFuzzy = Set<String>()

                for ep in season.episodes {
                    var epExact = Set<String>()
                    var epFuzzy = Set<String>()
                    for t in ep.translations {
                        let effective = (useOriginalFallback && Self.isSubtitleName(t.name)) ? "Оригинал" : t.name
                        let key = Self.exactKey(for: effective)
                        if let group = exactGroups[key] {
                            epExact.formUnion(group)
                        }
                        if let fGroup = fuzzyGroups[key] {
                            epFuzzy.formUnion(fGroup)
                        }
                    }
                    sExact[ep.episode] = epExact
                    sFuzzy[ep.episode] = epFuzzy
                    seasonMatchedExact.formUnion(epExact)
                    seasonMatchedFuzzy.formUnion(epFuzzy)
                }

                exactEpMap[season.season] = sExact
                fuzzyEpMap[season.season] = sFuzzy
                exactSeasonMap[season.season] = seasonMatchedExact
                fuzzySeasonMap[season.season] = seasonMatchedFuzzy
            }

            self.sortedNames = sorted
            self.knownNamesSet = Set(sorted)
            self.sortedSeasons = result.seasons.map(\.season).sorted()
            self.episodesBySeason = sEpisodes
            self.episodeMap = epObjMap
            self.movieNames = []
            self.exactNamesByEpisode = exactEpMap
            self.exactNamesBySeason = exactSeasonMap
            self.fuzzyNamesByEpisode = fuzzyEpMap
            self.fuzzyNamesBySeason = fuzzySeasonMap
        } else {
            let movieTranslations = result.movie?.translations ?? result.seasons.first?.episodes.first?.translations ?? []
            let rawMovieNames = movieTranslations.map(\.name)
            let nonPlaceholder = rawMovieNames.filter { !isPlaceholderAudioTrackName($0) }
            let allMovieNames = nonPlaceholder.isEmpty ? rawMovieNames : nonPlaceholder
            let nonSubNames = allMovieNames.filter { !Self.isSubtitleName($0) }
            let effectiveNames = nonSubNames.isEmpty
                ? allMovieNames.map { Self.isSubtitleName($0) ? "Оригинал" : $0 }
                : allMovieNames
            let sorted = Array(Set(effectiveNames)).sorted()

            self.sortedNames = sorted
            self.knownNamesSet = Set(sorted)
            self.sortedSeasons = []
            self.episodesBySeason = [:]
            self.episodeMap = [:]
            self.movieNames = Set(sorted)
            self.exactNamesByEpisode = [:]
            self.exactNamesBySeason = [:]
            self.fuzzyNamesByEpisode = [:]
            self.fuzzyNamesBySeason = [:]
        }
    }

    func seasonHasTranslation(season: Int, name: String) -> Bool {
        if knownNamesSet.contains(name) {
            return fuzzyNamesBySeason[season]?.contains(name) == true
        }
        guard let names = exactNamesBySeason[season] else { return false }
        return names.contains(name) || names.contains(where: { allohaTranslationNamesMatch($0, name) })
    }

    func episodeHasTranslation(season: Int, episode: Int, name: String) -> Bool {
        if knownNamesSet.contains(name) {
            return fuzzyNamesByEpisode[season]?[episode]?.contains(name) == true
        }
        guard let names = exactNamesByEpisode[season]?[episode] else { return false }
        return names.contains(name) || names.contains(where: { allohaTranslationNamesMatch($0, name) })
    }

    func episode(season: Int, episode: Int) -> AllohaEpisode? {
        episodeMap[season]?[episode]
    }
}
