import Foundation

enum AllohaRuntimeParser {
    static func parsePayload(_ payload: String, baseURL: String, headers: [String: String]) -> [String: Any]? {
        guard let url = URL(string: baseURL) else { return nil }

        if let stream = parseAllohaBNsiStream(payload, baseURL: url, headers: headers) {
            return stream
        }

        // Дополнительная попытка: ищем hlsSource внутри других ключей (сериалы)
        if let nested = extractNestedHlsSourcePayload(payload) {
            if let stream = parseAllohaBNsiStream(nested, baseURL: url, headers: headers) {
                return stream
            }
        }

        if let fallback = firstPreferredStreamURL(in: payload, baseURL: url) {
            var introRange: [String: Any]? = nil
            var outroRange: [String: Any]? = nil
            if let data = payload.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let skips = extractSkips(from: object)
                introRange = skips["intro"] as? [String: Any]
                outroRange = skips["outro"] as? [String: Any]
            }
            return [
                "videoURL": fallback.absoluteString,
                "audioTracks": [],
                "audioVariants": [],
                "subtitles": subtitleTracks(in: payload, baseURL: url),
                "qualityVariants": [],
                "httpHeaders": headers,
                "introRange": (introRange ?? NSNull()) as Any,
                "outroRange": (outroRange ?? NSNull()) as Any
            ]
        }

        return nil
    }

    /// Ищет hlsSource внутри прочих JSON-общектов (для сериалов Alloha)
    private static func extractNestedHlsSourcePayload(_ payload: String) -> String? {
        guard let data = payload.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        // Обходим возможные обёртки: ["data"]["hlsSource"], ["result"]["hlsSource"], и т..д.
        let wrapperKeys = ["data", "result", "payload", "response", "content", "body"]
        if let dict = root as? [String: Any] {
            for key in wrapperKeys {
                if let nested = dict[key] as? [String: Any],
                   nested["hlsSource"] != nil,
                   let nestedData = try? JSONSerialization.data(withJSONObject: nested),
                   let nestedStr = String(data: nestedData, encoding: .utf8) {
                    return nestedStr
                }
            }
            // Также проверяем если корень сам содержит hlsSource (это уже обработается в parseAllohaBNsiStream)
            if dict["hlsSource"] != nil { return nil }
        }
        return nil
    }

    private static func parseAllohaBNsiStream(_ payload: String, baseURL: URL, headers: [String: String]) -> [String: Any]? {
        let candidates = [payload] + embeddedJSONObjectCandidates(in: payload)

        for candidate in candidates {
            guard let data = candidate.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let source = object["hlsSource"] as? [[String: Any]] else {
                continue
            }

            var perDubQualities: [[[String: Any]]] = []
            var audioVariants: [[String: Any]] = []
            var mirrorMap: [String: [String]] = [:]
            var masterURL: URL?
            var adaptiveURL: URL?

            for (index, item) in source.enumerated() {
                guard let quality = item["quality"] as? [String: Any] else { continue }
                var allItemVariants: [[String: Any]] = []
                var itemMasterURL: URL?
                var itemAdaptiveURL: URL?

                // Сортируем качества по убыванию: 2160 -> 1440 -> 1080 -> 720 -> 480 -> 360
                let sortedLabels = quality.keys.sorted { qualityHeight($0) > qualityHeight($1) }

                for label in sortedLabels {
                    let lowerLabel = label.lowercased()
                    // Строго отфильтровываем AV1 кодек (av1/av01), так как AVPlayer на iOS не поддерживает его (код ошибки -11848 / -15517)
                    if lowerLabel.contains("av1") || lowerLabel.contains("av01") {
                        continue
                    }
                    guard let rawValue = quality[label] else { continue }

                    var candidateURLs: [URL] = []
                    for rawURL in qualityURLStrings(from: rawValue) {
                        let lowerRaw = rawURL.lowercased()
                        if lowerRaw.contains("av1") || lowerRaw.contains("av01") {
                            continue
                        }
                        let urls = allohaURLs(from: rawURL, baseURL: baseURL).filter { url in
                            let lower = url.absoluteString.lowercased()
                            return !lower.contains("av1") && !lower.contains("av01")
                        }
                        for url in urls where !candidateURLs.contains(url) {
                            candidateURLs.append(url)
                        }
                    }

                    guard !candidateURLs.isEmpty else { continue }

                    if masterURL == nil {
                        masterURL = candidateURLs.first(where: { $0.lastPathComponent.lowercased().contains("master.m3u8") })
                    }
                    if adaptiveURL == nil {
                        adaptiveURL = preferredAdaptiveURL(in: candidateURLs)
                    }
                    if itemMasterURL == nil {
                        itemMasterURL = candidateURLs.first(where: { $0.lastPathComponent.lowercased().contains("master.m3u8") })
                    }
                    if itemAdaptiveURL == nil {
                        itemAdaptiveURL = preferredAdaptiveURL(in: candidateURLs)
                    }
                    guard let target = candidateURLs.first(where: { !$0.lastPathComponent.lowercased().contains("master.m3u8") }) ?? candidateURLs.first else {
                        continue
                    }

                    let fallbackUrls = candidateURLs
                        .filter { $0.absoluteString != target.absoluteString }
                        .map(\.absoluteString)
                    if !fallbackUrls.isEmpty {
                        mirrorMap[target.absoluteString] = fallbackUrls
                    }

                    let normLabel = normalizedQualityLabel(label)
                    let variant: [String: Any] = [
                        "label": normLabel,
                        "bandwidth": NSNull(),
                        "resolution": NSNull(),
                        "url": target.absoluteString,
                        "fallbackUrls": fallbackUrls
                    ]
                    allItemVariants.append(variant)
                }

                // На Alloha потоки 1440p/2160p идут в AV1 (.ts) и ломают AVPlayer (-11848).
                // Оставляем <= 1080p (H.264/HEVC), а > 1080p держим только если нет <= 1080p вариантов.
                let standardPlayable = allItemVariants.filter { qualityHeight(($0["label"] as? String) ?? "") <= 1080 }
                let filteredItemVariants = standardPlayable.isEmpty ? allItemVariants : standardPlayable

                let sortedItemVariants = filteredItemVariants.sorted {
                    qualityHeight(($0["label"] as? String) ?? "") > qualityHeight(($1["label"] as? String) ?? "")
                }
                let chosenAudioURL = sortedItemVariants.first.flatMap { URL(string: ($0["url"] as? String) ?? "") }
                    ?? itemMasterURL
                    ?? itemAdaptiveURL
                if let chosenAudioURL {
                    let audioIdStr: String = {
                        if let rawId = item["audioId"] {
                            let s = String(describing: rawId).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !s.isEmpty && s != "<null>" { return s }
                        }
                        return ""
                    }()
                    audioVariants.append([
                        "id": "\(index)-\(chosenAudioURL.absoluteString)",
                        "title": audioVariantTitle(from: item, index: index),
                        "url": chosenAudioURL.absoluteString,
                        "audioId": audioIdStr,
                        "isDefault": (item["default"] as? Bool) ?? false,
                        "qualityVariants": sortedItemVariants
                    ])
                    perDubQualities.append(sortedItemVariants)
                }
            }

            let deduplicatedAudioVariants = deduplicatedAudioVariants(audioVariants)
            let preferredAudio = deduplicatedAudioVariants.first(where: {
                isRussianTranslation($0["title"] as? String)
            }) ?? deduplicatedAudioVariants.first

            // Не смешиваем качества всех 15 озвучек в один плоский список: берём качества выбранной дорожки.
            let defaultQualityVariants = (preferredAudio?["qualityVariants"] as? [[String: Any]])
                ?? perDubQualities.first
                ?? []
            let firstURL = preferredAudio?["url"] as? String
            let pickedURL = (defaultQualityVariants.first?["url"] as? String)
                ?? firstURL
                ?? masterURL?.absoluteString
                ?? adaptiveURL?.absoluteString
            guard let pickedURL else { continue }

            let skips = extractSkips(from: object)
            var edgeSessionDict: [String: Any]? = nil
            if let wsUrl = (object["pnr"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !wsUrl.isEmpty,
               let sid = (object["pnk"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
                let pnw: Int = {
                    if let n = object["pnw"] as? Int { return n }
                    if let n = object["pnw"] as? NSNumber { return n.intValue }
                    if let s = object["pnw"] as? String, let n = Int(s) { return n }
                    return 0
                }()
                let pnc: [String] = (object["pnc"] as? [Any])?.compactMap {
                    let s = String(describing: $0).trimmingCharacters(in: .whitespacesAndNewlines)
                    return s.isEmpty ? nil : s
                } ?? []
                edgeSessionDict = [
                    "wsUrl": wsUrl,
                    "sid": sid,
                    "refreshSeconds": pnw,
                    "playlistControls": pnc
                ]
            }
            var parsedResult: [String: Any] = [
                "videoURL": pickedURL,
                "audioTracks": [],
                "audioVariants": deduplicatedAudioVariants,
                "subtitles": subtitleTracks(in: payload, baseURL: baseURL),
                "qualityVariants": defaultQualityVariants,
                "mirrorUrlsByUrl": mirrorMap,
                "httpHeaders": headers,
                "introRange": (skips["intro"] ?? NSNull()) as Any,
                "outroRange": (skips["outro"] ?? NSNull()) as Any
            ]
            if let edgeSessionDict {
                parsedResult["edgeSession"] = edgeSessionDict
            }
            return parsedResult
        }

        return nil
    }

    private static func extractSkips(from object: [String: Any]) -> [String: Any?] {
        var result: [String: Any?] = ["intro": nil, "outro": nil]
        
        // Option 1: "skipTime" string format (e.g., "0-90,3453-3607")
        if let skipTime = object["skipTime"] as? String {
            let parts = skipTime.components(separatedBy: ",")
            if parts.count >= 1 {
                let times = parts[0].components(separatedBy: "-")
                if times.count == 2, let start = Double(times[0]), let end = Double(times[1]) {
                    result["intro"] = ["start": start, "end": end]
                }
            }
            if parts.count >= 2 {
                let times = parts[1].components(separatedBy: "-")
                if times.count == 2, let start = Double(times[0]), let end = Double(times[1]) {
                    result["outro"] = ["start": start, "end": end]
                }
            }
            if result["intro"] != nil || result["outro"] != nil {
                return result
            }
        }
        
        // Option 2: "skips": {"intro": [start, end], "outro": [start, end]}
        if let skips = object["skips"] as? [String: Any] {
            if let intro = skips["intro"] as? [Double], intro.count >= 2 {
                result["intro"] = ["start": intro[0], "end": intro[1]]
            }
            if let outro = skips["outro"] as? [Double], outro.count >= 2 {
                result["outro"] = ["start": outro[0], "end": outro[1]]
            }
            if result["intro"] != nil || result["outro"] != nil {
                return result
            }
        }
        
        // Option 3: "intro": {"start": start, "end": end}
        if let introObj = object["intro"] as? [String: Any],
           let start = introObj["start"] as? Double,
           let end = introObj["end"] as? Double {
            result["intro"] = ["start": start, "end": end]
        }
        
        // Option 4: "timecodes": [{"type": "intro", "start": start, "end": end}, {"type": "outro" ...}]
        if let timecodes = object["timecodes"] as? [[String: Any]] {
            if let intro = timecodes.first(where: { ($0["type"] as? String)?.lowercased() == "intro" }),
               let start = intro["start"] as? Double,
               let end = intro["end"] as? Double {
                result["intro"] = ["start": start, "end": end]
            }
            if let outro = timecodes.first(where: { ($0["type"] as? String)?.lowercased() == "outro" }),
               let start = outro["start"] as? Double,
               let end = outro["end"] as? Double {
                result["outro"] = ["start": start, "end": end]
            }
        }
        
        return result
    }

    private static func deduplicatedAudioVariants(_ variants: [[String: Any]]) -> [[String: Any]] {
        var seen = Set<String>()
        return variants.filter { variant in
            let key = variant["url"] as? String ?? ""
            return seen.insert(key).inserted
        }
    }

    private static func audioVariantTitle(from item: [String: Any], index: Int) -> String {
        if let title = firstAudioTitle(in: item) { return title }
        return "Озвучка \(index + 1)"
    }

    private static func qualityURLStrings(from value: Any) -> [String] {
        if let string = value as? String {
            return [string]
        }
        if let values = value as? [Any] {
            return values.flatMap { qualityURLStrings(from: $0) }
        }
        if let dictionary = value as? [String: Any] {
            let preferredKeys = ["url", "file", "src", "hls", "master", "manifest", "link"]
            let preferredValues = preferredKeys.compactMap { dictionary[$0] }.flatMap(qualityURLStrings)
            if !preferredValues.isEmpty { return preferredValues }
            return dictionary.values.flatMap(qualityURLStrings)
        }
        return []
    }

    private static func allohaURLs(from raw: String, baseURL: URL) -> [URL] {
        splitAllohaURLList(raw)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .compactMap { makeURL(from: $0, baseURL: baseURL) }
            .filter(isPlayable)
    }

    static func normalizedQualityLabel(_ label: String) -> String {
        let clean = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let height = qualityHeight(clean)
        if height > 0 {
            if height >= 2160 { return "4K" }
            return "\(height)p"
        }
        if clean.lowercased().hasSuffix("p") { return clean }
        return clean.isEmpty ? "Поток" : clean
    }

    static func qualityHeight(_ label: String) -> Int {
        let clean = label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.contains("4k") || clean.contains("2160") { return 2160 }
        if clean.contains("2k") || clean.contains("1440") { return 1440 }
        if clean.contains("1080") { return 1080 }
        if clean.contains("720") { return 720 }
        if clean.contains("480") { return 480 }
        if clean.contains("360") { return 360 }
        if clean.contains("240") { return 240 }
        if let regex = try? NSRegularExpression(pattern: #"(\d{3,4})"#),
           let match = regex.firstMatch(in: clean, range: NSRange(clean.startIndex..<clean.endIndex, in: clean)),
           let r = Range(match.range(at: 1), in: clean),
           let val = Int(clean[r]) {
            return val
        }
        return 0
    }

    private static func preferredAdaptiveURL(in urls: [URL]) -> URL? {
        if let master = urls.first(where: { $0.lastPathComponent.lowercased().contains("master.m3u8") }) {
            return master
        }
        if urls.count > 1 {
            let second = urls[1]
            if second.absoluteString.lowercased().contains(".m3u8") {
                return second
            }
        }
        return urls.first(where: { $0.absoluteString.lowercased().contains(".m3u8") })
    }

    private static func firstPreferredStreamURL(in payload: String, baseURL: URL) -> URL? {
        for key in ["hls", "dash", "mp4", "file", "url", "src", "stream", "manifest"] {
            let patterns = [
                #"\b"# + key + #"\s*:\s*"([^"]+)""#,
                #"\b"# + key + #"\s*:\s*'([^']+)'"#,
                #"""# + key + #""\s*:\s*"([^"]+)""#,
                #"""# + key + #""\s*:\s*'([^']+)'"#,
                #"\b"# + key + #"\s*=\s*"([^"]+)""#,
                #"\b"# + key + #"\s*=\s*'([^']+)'"#
            ]

            for pattern in patterns {
                if let value = firstCapture(in: payload, pattern: pattern),
                   let url = makeURL(from: value, baseURL: baseURL),
                   isPlayable(url) {
                    return url
                }
            }
        }

        return firstURL(in: payload, matchingExtensions: ["m3u8", "mp4", "mpd"], baseURL: baseURL)
            ?? firstEscapedURL(in: payload, matchingExtensions: ["m3u8", "mp4", "mpd"], baseURL: baseURL)
    }

    static func subtitleTracks(in payload: String, baseURL: URL) -> [[String: Any]] {
        let patterns = [
            #"\{\s*"url"\s*:\s*"([^"]+\.(?:vtt|srt)(?:\?[^"]*)?)"\s*,\s*"name"\s*:\s*"([^"]+)""#,
            #"\{\s*url\s*:\s*"([^"]+\.(?:vtt|srt)(?:\?[^"]*)?)"\s*,\s*name\s*:\s*"([^"]+)""#,
            #"\{\s*"name"\s*:\s*"([^"]+)"\s*,\s*"url"\s*:\s*"([^"]+\.(?:vtt|srt)(?:\?[^"]*)?)""#,
            #"\{\s*"(?:title|label)"\s*:\s*"([^"]+)"\s*,\s*"url"\s*:\s*"([^"]+\.(?:vtt|srt)(?:\?[^"]*)?)""#,
            #"\{\s*"url"\s*:\s*"([^"]+\.(?:vtt|srt)(?:\?[^"]*)?)"\s*,\s*"(?:title|label)"\s*:\s*"([^"]+)""#,
            #"\[([^\]]+)\]\s*([^\s,;\"'\[\]]+\.(?:vtt|srt)(?:\?[^\s,;\"'\[\]]*)?)"#,
            #"<track\b[^>]*\bsrc=["']([^"']+\.(?:vtt|srt)[^"']*)["'][^>]*\blabel=["']([^"']+)["']"#,
            #"<track\b[^>]*\blabel=["']([^"']+)["'][^>]*\bsrc=["']([^"']+\.(?:vtt|srt)[^"']*)["']"#,
            #"["']?subtitle["']?\s*:\s*["']([^"']+\.(?:vtt|srt)(?:\?[^"']*)?)["']"#,
            #"["']?subtitles["']?\s*:\s*["']([^"']+\.(?:vtt|srt)(?:\?[^"']*)?)["']"#
        ]

        var tracks: [[String: Any]] = []

        // Direct JSON object array decoding if payload is JSON
        if let data = payload.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let subList = (obj["subtitles"] as? [[String: Any]]) ?? (obj["tracks"] as? [[String: Any]]) {
                for item in subList {
                    let urlStr = (item["url"] as? String) ?? (item["src"] as? String) ?? (item["file"] as? String) ?? ""
                    let nameStr = (item["name"] as? String) ?? (item["label"] as? String) ?? (item["title"] as? String) ?? "Субтитры"
                    let splitUrls = splitAllohaURLList(urlStr)
                    if let primaryRaw = splitUrls.first, let u = makeURL(from: primaryRaw, baseURL: baseURL) {
                        tracks.append(["name": nameStr, "url": u.absoluteString])
                    }
                }
            } else if let subStr = (obj["subtitles"] as? String) ?? (obj["subtitle"] as? String) {
                let subPatterns = [#"\[([^\]]+)\]\s*([^\s,;\"'\[\]]+\.(?:vtt|srt)(?:\?[^\s,;\"'\[\]]*)?)"#]
                for p in subPatterns {
                    tracks.append(contentsOf: subtitleTracks(in: subStr, pattern: p, baseURL: baseURL))
                }
            }
        }

        for pattern in patterns {
            tracks.append(contentsOf: subtitleTracks(in: payload, pattern: pattern, baseURL: baseURL))
        }

        if tracks.isEmpty, let url = firstURL(in: payload, matchingExtensions: ["vtt", "srt"], baseURL: baseURL) {
            tracks.append(["name": "Субтитры", "url": url.absoluteString])
        }
        var seen = Set<String>()
        return tracks.filter { track in
            let key = track["url"] as? String ?? ""
            return !key.isEmpty && seen.insert(key).inserted
        }
    }

    private static func embeddedJSONObjectCandidates(in payload: String) -> [String] {
        var candidates = balancedJSONObjectCandidates(containing: #"\"hlsSource\""#, in: payload)
        candidates.append(contentsOf: balancedJSONObjectCandidates(containing: "hlsSource", in: payload))
        let pattern = #"\{[^{}]*"hlsSource"\s*:\s*\[[\s\S]*?\]\s*(?:,[\s\S]*?)?\}"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let range = NSRange(payload.startIndex..<payload.endIndex, in: payload)
            candidates.append(contentsOf: regex.matches(in: payload, range: range).compactMap { match in
                guard let r = Range(match.range, in: payload) else { return nil }
                return String(payload[r])
            })
        }
        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    private static func balancedJSONObjectCandidates(containing marker: String, in payload: String) -> [String] {
        var candidates: [String] = []
        var searchStart = payload.startIndex
        while let markerRange = payload.range(of: marker, options: [.caseInsensitive], range: searchStart..<payload.endIndex) {
            guard let objectStart = payload[..<markerRange.lowerBound].lastIndex(of: "{"),
                  let objectEnd = balancedObjectEnd(from: objectStart, in: payload) else {
                searchStart = markerRange.upperBound
                continue
            }
            candidates.append(String(payload[objectStart...objectEnd]))
            searchStart = markerRange.upperBound
        }
        return candidates
    }

    private static func balancedObjectEnd(from start: String.Index, in payload: String) -> String.Index? {
        var depth = 0
        var quoted = false
        var escaped = false
        var index = start
        while index < payload.endIndex {
            let char = payload[index]
            if escaped {
                escaped = false
            } else if char == "\\" {
                escaped = true
            } else if char == "\"" {
                quoted.toggle()
            } else if !quoted {
                if char == "{" {
                    depth += 1
                } else if char == "}" {
                    depth -= 1
                    if depth == 0 { return index }
                }
            }
            index = payload.index(after: index)
        }
        return nil
    }

    private static func splitAllohaURLList(_ rawValue: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\s+or\s+"#, options: [.caseInsensitive]) else {
            return rawValue.components(separatedBy: " or ")
        }
        let range = NSRange(rawValue.startIndex..<rawValue.endIndex, in: rawValue)
        let normalized = regex.stringByReplacingMatches(in: rawValue, range: range, withTemplate: "\u{0}")
        return normalized.components(separatedBy: "\u{0}")
    }

    private static func decodeJavaScriptString(_ value: String) -> String {
        let quoted = "\"\(value)\""
        if let data = quoted.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(String.self, from: data) {
            return decoded
        }
        return value
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .replacingOccurrences(of: "\\u003d", with: "=")
            .replacingOccurrences(of: "\\u002f", with: "/")
            .replacingOccurrences(of: "\\u003a", with: ":")
            .replacingOccurrences(of: "\\u0025", with: "%")
            .replacingOccurrences(of: "\\n", with: "")
            .replacingOccurrences(of: "\\t", with: "")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    private static func makeURL(from rawValue: String, baseURL: URL) -> URL? {
        let cleanValue = decodeJavaScriptString(rawValue)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#x2F;", with: "/")
            .replacingOccurrences(of: "&#47;", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard !cleanValue.isEmpty else { return nil }
        if cleanValue.hasPrefix("//") {
            return URL(string: "https:\(cleanValue)")
        }
        if let absolute = URL(string: cleanValue), absolute.scheme != nil {
            return absolute
        }
        return URL(string: cleanValue, relativeTo: baseURL)?.absoluteURL
    }

    private static func isPlayable(_ url: URL) -> Bool {
        let urlString = url.absoluteString.lowercased()
        return urlString.contains(".m3u8") || urlString.contains(".mpd") || urlString.contains(".mp4")
    }

    private static func firstCapture(in text: String, pattern: String, captureGroup: Int = 1) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > captureGroup,
              let r = Range(match.range(at: captureGroup), in: text) else {
            return nil
        }
        return String(text[r])
    }

    private static func firstURL(in text: String, matchingExtensions extensions: [String], baseURL: URL) -> URL? {
        let escaped = extensions.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let pattern = #"https?:\/\/[^\s"'<>\\]+\.("# + escaped + #")(?:\?[^\s"'<>\\]*)?"#
        guard let value = firstCapture(in: text, pattern: pattern, captureGroup: 0) else { return nil }
        return makeURL(from: value, baseURL: baseURL)
    }

    private static func firstEscapedURL(in text: String, matchingExtensions extensions: [String], baseURL: URL) -> URL? {
        let escaped = extensions.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let pattern = #"https?:\\\/\\\/[^\s"'<>]+\.("# + escaped + #")(?:\?[^\s"'<>\\]*)?"#
        guard let value = firstCapture(in: text, pattern: pattern, captureGroup: 0) else { return nil }
        return makeURL(from: value, baseURL: baseURL)
    }

    private static func subtitleTracks(in text: String, pattern: String, baseURL: URL) -> [[String: Any]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            if match.numberOfRanges >= 3,
               let firstRange = Range(match.range(at: 1), in: text),
               let secondRange = Range(match.range(at: 2), in: text) {
                let first = String(text[firstRange])
                let second = String(text[secondRange])
                let urlCandidate = first.contains(".vtt") || first.contains(".srt") ? first : second
                let nameCandidate = urlCandidate == first ? second : first
                let primaryUrl = splitAllohaURLList(urlCandidate).first ?? urlCandidate
                guard let url = makeURL(from: primaryUrl, baseURL: baseURL) else { return nil }
                return ["name": decodeJavaScriptString(nameCandidate), "url": url.absoluteString]
            } else if match.numberOfRanges >= 2,
                      let urlRange = Range(match.range(at: 1), in: text) {
                let urlCandidate = String(text[urlRange])
                let primaryUrl = splitAllohaURLList(urlCandidate).first ?? urlCandidate
                guard let url = makeURL(from: primaryUrl, baseURL: baseURL) else { return nil }
                return ["name": "Субтитры", "url": url.absoluteString]
            }
            return nil
        }
    }

    private static func firstAudioTitle(in value: Any) -> String? {
        if let dictionary = value as? [String: Any] {
            for key in preferredAudioTitleKeys {
                if let title = stringTitle(from: dictionary[key]) {
                    return title
                }
            }
            let candidates = dictionary
                .filter { key, val in isLikelyAudioTitleKey(key) && stringTitle(from: val) != nil }
                .compactMap { stringTitle(from: $0.value) }
            if let title = candidates.first {
                return title
            }
            for key in preferredAudioContainerKeys {
                if let nested = dictionary[key], let title = firstAudioTitle(in: nested) {
                    return title
                }
            }
            for (key, nested) in dictionary where !isIgnoredAudioTitleContainer(key) {
                if let title = firstAudioTitle(in: nested) {
                    return title
                }
            }
        }
        if let array = value as? [Any] {
            for item in array {
                if let title = firstAudioTitle(in: item) {
                    return title
                }
            }
        }
        return nil
    }

    private static var preferredAudioTitleKeys: [String] {
        [
            "translation", "translationName", "translation_name", "translator", "translatorName", "translator_name",
            "studio", "studioName", "studio_name", "voice", "voiceName", "voice_name", "voiceover", "dub",
            "dubbing", "name", "title", "label"
        ]
    }

    private static var preferredAudioContainerKeys: [String] {
        ["translation", "translator", "voice", "voiceover", "dub", "dubbing", "studio", "data"]
    }

    private static func isLikelyAudioTitleKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        return lower.contains("translation")
            || lower.contains("translator")
            || lower.contains("studio")
            || lower.contains("voice")
            || lower.contains("dub")
            || lower == "name"
            || lower == "title"
            || lower == "label"
    }

    private static func isIgnoredAudioTitleContainer(_ key: String) -> Bool {
        let lower = key.lowercased()
        return lower == "quality"
            || lower.contains("source")
            || lower.contains("hls")
            || lower.contains("url")
            || lower.contains("file")
    }

    private static func stringTitle(from value: Any?) -> String? {
        guard let value else { return nil }
        if let string = value as? String {
            let clean = decodeJavaScriptString(string)
                .replacingOccurrences(of: "_", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty,
                  !clean.localizedCaseInsensitiveContains(".m3u8"),
                  URL(string: clean)?.scheme == nil else {
                return nil
            }
            return clean
        }
        if value is NSNumber { return nil }
        return nil
    }

    struct FileGroupInfo {
        let activeGroupId: String?
        let groupsByTranslationId: [String: String]
        let groupsByTranslationName: [String: String]
        let releaseQualityByTranslationId: [String: String]
    }

    static func extractFileGroupInfo(from payload: String) -> FileGroupInfo? {
        guard payload.contains("fileList") || payload.contains("\"type\"") && payload.contains("\"active\"") else {
            return nil
        }

        let jsonData: Data? = {
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{"), let d = trimmed.data(using: .utf8) {
                return d
            }
            if let quoted = firstCapture(in: payload, pattern: #"fileList\s*=\s*JSON\.parse\(\s*'((?:\\.|[^'\\])*)'\s*\)"#) {
                let unescaped = quoted
                    .replacingOccurrences(of: "\\'", with: "'")
                    .replacingOccurrences(of: "\\\\", with: "\\")
                return unescaped.data(using: .utf8)
            }
            if let quoted = firstCapture(in: payload, pattern: #"fileList\s*=\s*JSON\.parse\(\s*"((?:\\.|[^"\\])*)"\s*\)"#) {
                let decoded = decodeJavaScriptString(quoted)
                return decoded.data(using: .utf8)
            }
            return nil
        }()

        guard let jsonData,
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }

        func groupIdentifier(from entry: [String: Any]) -> String? {
            if let idFile = entry["id_file"] {
                let s = String(describing: idFile).trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty && s != "<null>" && s.lowercased() != "null" && s != "0" {
                    return s
                }
            }
            if let id = entry["id"] {
                let s = String(describing: id).trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty && s != "<null>" && s.lowercased() != "null" && s != "0" {
                    return s
                }
            }
            return nil
        }

        var activeGroupId: String?
        if let active = root["active"] as? [String: Any] {
            activeGroupId = groupIdentifier(from: active)
        }

        var byId: [String: String] = [:]
        var byName: [String: String] = [:]
        var releaseById: [String: String] = [:]

        func ingestEntry(_ entry: [String: Any], fallbackTranslationKey: String? = nil) {
            guard let gid = groupIdentifier(from: entry) else { return }
            let tidRaw = entry["id_translation"].map { String(describing: $0) }
                ?? fallbackTranslationKey?.replacingOccurrences(of: "t", with: "")
            if let tidRaw = tidRaw?.trimmingCharacters(in: .whitespacesAndNewlines),
               !tidRaw.isEmpty, tidRaw != "<null>" {
                byId[tidRaw] = gid
                if let q = entry["quality"] as? String, !q.isEmpty {
                    releaseById[tidRaw] = q
                }
            }
            if let name = (entry["translation"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                let norm = normalizedAllohaTranslationName(name).lowercased()
                byName[name] = gid
                if !norm.isEmpty { byName[norm] = gid }
            }
        }

        func traverse(_ node: Any, currentKey: String? = nil) {
            guard let dict = node as? [String: Any] else {
                if let arr = node as? [Any] {
                    arr.forEach { traverse($0, currentKey: nil) }
                }
                return
            }
            if dict["id_translation"] != nil || (dict["id"] != nil && dict["translation"] != nil) {
                ingestEntry(dict, fallbackTranslationKey: currentKey)
                return
            }
            for (k, v) in dict {
                traverse(v, currentKey: k)
            }
        }

        if let allNode = root["all"] {
            traverse(allNode)
        }

        guard activeGroupId != nil || !byId.isEmpty || !byName.isEmpty else {
            return nil
        }
        return FileGroupInfo(
            activeGroupId: activeGroupId,
            groupsByTranslationId: byId,
            groupsByTranslationName: byName,
            releaseQualityByTranslationId: releaseById
        )
    }
}

/// Pure-Foundation policy for Alloha's split playlist (`playlist_hash` + `Authorizations`)
/// vs media-segment (`edge_hash`) stream auth headers, plus iframe autoplay normalization.
enum AllohaStreamHeaderPolicy {
    static let playlistControlKey = "x-sloosh-playlist-control"
    static let segmentControlKey = "x-sloosh-segment-control"

    /// Ensures `autoplay=1` is present on the resolver iframe URL so the player boots its
    /// WebSocket `config_update` (`edge_hash` / `playlist_hash`) and `xhrSetup` (`Authorizations`)
    /// without waiting for a manual play click.
    static func iframeURLWithAutoplay(_ url: URL) -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        var items = comps.queryItems ?? []
        if let existingIdx = items.firstIndex(where: { $0.name.lowercased() == "autoplay" }) {
            if items[existingIdx].value == "1" {
                return url
            }
            items[existingIdx] = URLQueryItem(name: "autoplay", value: "1")
        } else {
            items.append(URLQueryItem(name: "autoplay", value: "1"))
        }
        comps.queryItems = items
        return comps.url ?? url
    }

    /// Returns a strictly cross-origin HTTPS baseURL for the wrapper document that hosts the
    /// Alloha `<iframe>`. Alloha's player intentionally corrupts its `/bnsi` `Borth` signature
    /// whenever `window.frameElement !== null` (which is true in same-origin iframes).
    static func crossOriginWrapperBaseURL(for iframeURL: URL) -> URL {
        let host = (iframeURL.host ?? "").lowercased()
        if host == "sloosh.app" || host.hasSuffix(".sloosh.app") {
            return URL(string: "https://embed.sloosh.local/")!
        }
        return URL(string: "https://sloosh.app/")!
    }

    /// Evaluates whether captured headers contain complete or partial Alloha playback auth.
    static func authReadiness(for headers: [String: String]) -> (
        hasSegmentControl: Bool,
        hasPlaylistControl: Bool,
        hasBearerAuth: Bool,
        hasPlaylistAuth: Bool,
        hasFullAuth: Bool
    ) {
        let lower = lowercased(headers)
        let hasSegment = nonEmpty(lower[segmentControlKey]) != nil
        let hasPlaylistCtrl = nonEmpty(lower[playlistControlKey]) != nil
        let hasBearer = nonEmpty(lower["authorizations"]) != nil
            || nonEmpty(lower["authorization"]) != nil
        let hasPlaylist = hasBearer || hasPlaylistCtrl
        let hasFull = hasSegment && hasBearer && hasPlaylistCtrl
        return (hasSegment, hasPlaylistCtrl, hasBearer, hasPlaylist, hasFull)
    }

    /// Returns `true` only once live player runtime auth has arrived (WS `edge_hash` or
    /// `xhrSetup` `Authorizations` Bearer). Static `pnc[0]` parsed synchronously from `/bnsi/`
    /// JSON alone does NOT count as live runtime auth and must not cut short the resolver wait.
    static func hasLiveRuntimeAuth(for headers: [String: String]) -> Bool {
        let r = authReadiness(for: headers)
        return r.hasSegmentControl || r.hasBearerAuth
    }

    /// Returns `true` when resolved playback headers are complete enough to cache across calls.
    /// Streams carrying an `edgeSession` require full auth (`edge_hash` + `playlist_hash` +
    /// `Authorizations`) so a timed-out partial resolve is never re-served from cache on retry.
    static func shouldCacheResolvedHeaders(_ headers: [String: String], hasEdgeSession: Bool) -> Bool {
        let r = authReadiness(for: headers)
        if hasEdgeSession {
            return r.hasFullAuth
        }
        return r.hasFullAuth || r.hasSegmentControl || r.hasBearerAuth || r.hasPlaylistControl
    }

    /// Computes upstream-safe HTTP headers for a playlist (`.m3u8`) or media segment request.
    /// Routes `x-sloosh-playlist-control` to `Accepts-Controls` on playlists and
    /// `x-sloosh-segment-control` on segments, and strips all internal `x-sloosh-*` / `x-neo-*` keys.
    static func effectiveHeaders(from rawHeaders: [String: String], isPlaylist: Bool) -> [String: String] {
        var result: [String: String] = [:]
        let lower = lowercased(rawHeaders)

        for (k, v) in rawHeaders {
            let lk = k.lowercased()
            if lk.hasPrefix("x-sloosh-")
                || lk.hasPrefix("x-neo-")
                || lk == "accepts-controls"
                || lk == "borth"
                || lk == "content-type"
                || lk == "x-requested-with" {
                continue
            }
            result[k] = v
        }

        let controlToken: String?
        if isPlaylist {
            controlToken = nonEmpty(lower[playlistControlKey])
                ?? nonEmpty(lower["accepts-controls"])
                ?? nonEmpty(lower[segmentControlKey])
        } else {
            controlToken = nonEmpty(lower[segmentControlKey])
                ?? nonEmpty(lower["accepts-controls"])
                ?? nonEmpty(lower[playlistControlKey])
        }

        if let controlToken {
            result["Accepts-Controls"] = controlToken
        }

        return result
    }

    private static func lowercased(_ dict: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        out.reserveCapacity(dict.count)
        for (k, v) in dict {
            out[k.lowercased()] = v
        }
        return out
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Pure-Foundation configuration and protocol helpers for Alloha's live WebSocket
/// edge-token keepalive session (`pnr` / `pnk` / `pnw` / `pnc` -> `config_update`).
struct AllohaEdgeSessionConfig: Equatable, Sendable {
    struct ConfigUpdate: Equatable, Sendable {
        let edgeHash: String
        let playlistHash: String?
        let ttlSeconds: Int
    }

    let wsURL: String
    let sid: String
    let refreshSeconds: Int
    let playlistControls: [String]
    let origin: String
    let userAgent: String
    let resolution: String
    let trackId: String

    init(
        wsURL: String,
        sid: String,
        refreshSeconds: Int = 0,
        playlistControls: [String] = [],
        origin: String,
        userAgent: String,
        resolution: String,
        trackId: String
    ) {
        self.wsURL = wsURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sid = sid.trimmingCharacters(in: .whitespacesAndNewlines)
        self.refreshSeconds = max(0, refreshSeconds)
        self.playlistControls = playlistControls
        self.origin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        self.userAgent = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        self.resolution = Self.normalizedResolution(from: resolution)
        self.trackId = trackId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init?(
        dictionary: [String: Any]?,
        headers: [String: String],
        resolution: String?,
        trackId: String?
    ) {
        guard let dict = dictionary,
              let ws = (dict["wsUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !ws.isEmpty,
              let sid = (dict["sid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty else {
            return nil
        }
        let lowerHeaders = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
        let origin = lowerHeaders["origin"]
            ?? lowerHeaders["referer"].flatMap { URL(string: $0) }.flatMap { url in
                guard let scheme = url.scheme, let host = url.host else { return nil }
                return "\(scheme)://\(host)"
            }
            ?? ""
        let ua = lowerHeaders["user-agent"]
            ?? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        let pnw: Int = {
            if let n = dict["refreshSeconds"] as? Int { return n }
            if let n = dict["refreshSeconds"] as? NSNumber { return n.intValue }
            return 0
        }()
        let pnc = (dict["playlistControls"] as? [String]) ?? []

        self.init(
            wsURL: ws,
            sid: sid,
            refreshSeconds: pnw,
            playlistControls: pnc,
            origin: origin,
            userAgent: ua,
            resolution: Self.normalizedResolution(from: resolution),
            trackId: trackId ?? ""
        )
    }

    var sessionIdentity: String {
        "\(wsURL)|\(sid)|\(origin)|\(userAgent)"
    }

    func websocketURL(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> URL? {
        guard var comps = URLComponents(string: wsURL) else { return nil }
        var items = comps.queryItems ?? []
        items.removeAll { $0.name == "sid" || $0.name == "v" || $0.name == "t" }
        items.append(URLQueryItem(name: "sid", value: sid))
        items.append(URLQueryItem(name: "v", value: "2.1"))
        items.append(URLQueryItem(name: "t", value: String(nowMs)))
        comps.queryItems = items
        return comps.url
    }

    /// Proactive refresh interval (seconds) so `playback_start` requests a fresh `edge_hash`
    /// well before nginx invalidates the current token.
    func nextRefreshDelaySeconds(ttlSeconds: Int) -> TimeInterval {
        let effectiveTtl = ttlSeconds > 0 ? ttlSeconds : (refreshSeconds > 0 ? refreshSeconds : 60)
        let bounded = refreshSeconds > 0 ? min(effectiveTtl, refreshSeconds) : effectiveTtl
        return TimeInterval(max(18, bounded - 18))
    }

    static func normalizedResolution(from qualityLabel: String?) -> String {
        guard let raw = qualityLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "1080"
        }
        let digits = raw.filter(\.isNumber)
        if !digits.isEmpty {
            return digits
        }
        return "1080"
    }

    static func makePlaybackMessageJSON(
        type: String,
        currentTime: Double,
        resolution: String,
        trackId: String,
        speed: Double = 1.0,
        subtitle: Int = -1,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> String? {
        let payload: [String: Any] = [
            "type": type,
            "current_time": max(0, Int(currentTime.isFinite ? floor(currentTime) : 0)),
            "resolution": normalizedResolution(from: resolution),
            "track_id": trackId,
            "speed": speed,
            "subtitle": subtitle,
            "ts": nowMs
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    static func parseConfigUpdate(from text: String) -> ConfigUpdate? {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["type"] as? String) == "config_update",
              let edgeHash = (json["edge_hash"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !edgeHash.isEmpty else {
            return nil
        }
        let playlistHash = (json["playlist_hash"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ttl: Int = {
            if let n = json["ttl"] as? Int { return n }
            if let n = json["ttl"] as? NSNumber { return n.intValue }
            if let s = json["ttl"] as? String, let n = Int(s) { return n }
            return 60
        }()
        return ConfigUpdate(
            edgeHash: edgeHash,
            playlistHash: (playlistHash?.isEmpty == false) ? playlistHash : nil,
            ttlSeconds: ttl
        )
    }
}

/// Pure-Foundation playback buffering, HTTP segment retry, WebSocket guard, and
/// non-destructive stall recovery policy for Primary (Alloha) streaming.
enum AllohaPlaybackResiliencePolicy {
    // The proxy reports infinity until its first segment. Keep that sentinel
    // for recovery decisions, but never convert it to an integer for logging.
    static func stallTiming(elapsed: TimeInterval, proxyIdle: TimeInterval) -> String {
        func seconds(_ value: TimeInterval) -> String {
            guard let whole = Int(exactly: value.rounded(.towardZero)) else { return "unknown" }
            return "\(whole)s"
        }
        let idle = proxyIdle == .infinity ? "no-transfer" : seconds(proxyIdle)
        return "elapsed=\(seconds(elapsed)), proxyIdle=\(idle)"
    }

    enum NetworkTier: Equatable, Sendable {
        case offline
        case constrained
        case cellular
        case wifi
    }

    enum StallRecoveryAction: Equatable, Sendable {
        case wait
        case nudgeEdgeAndPlay
        case forceReconnectEdgeAndPlay
        case switchMirror
        case fullReload
    }

    static func preferredForwardBufferDuration(
        tier: NetworkTier,
        isLowPowerMode: Bool,
        isLocal: Bool
    ) -> TimeInterval {
        if isLocal || tier == .offline { return 0.0 }
        if isLowPowerMode || tier == .constrained { return 12.0 }
        switch tier {
        case .wifi: return 35.0
        case .cellular: return 25.0
        case .constrained, .offline: return 0.0
        }
    }

    static func isRetryableHTTPStatus(_ statusCode: Int) -> Bool {
        statusCode == 408 || statusCode == 429 || (500...599).contains(statusCode)
    }

    static func shouldReuseCachedEdgeHash(
        latestHash: String?,
        tokensReceivedCount: Int,
        tokenAgeSeconds: TimeInterval,
        rejectedHash: String?
    ) -> Bool {
        guard let hash = latestHash, !hash.isEmpty,
              tokensReceivedCount > 0,
              tokenAgeSeconds >= 0, tokenAgeSeconds < 1.5 else {
            return false
        }
        if let rejectedHash, !rejectedHash.isEmpty, hash == rejectedHash {
            return false
        }
        return true
    }

    static func shouldForceReconnectOnRefreshRequest(
        isSocketOpen: Bool,
        hasInFlightConnect: Bool,
        connectAgeSeconds: TimeInterval
    ) -> Bool {
        if isSocketOpen { return false }
        if hasInFlightConnect && connectAgeSeconds >= 0 && connectAgeSeconds < 4.0 {
            return false
        }
        return true
    }

    /// Picks the next rotating `pnc` playlist control token, advancing past `rejectedControl`
    /// whenever more than one token is available so a playlist HTTP 403 never retries with
    /// the exact same rejected `Accepts-Controls` header.
    static func nextPlaylistControl(
        in controls: [String],
        currentIndex: Int,
        rejectedControl: String?
    ) -> (token: String, nextIndex: Int)? {
        guard !controls.isEmpty else { return nil }
        let safeCurrent = ((currentIndex % controls.count) + controls.count) % controls.count
        if controls.count == 1 {
            return (controls[0], 0)
        }
        let rejectedTrimmed = rejectedControl?.trimmingCharacters(in: .whitespacesAndNewlines)
        for step in 1...controls.count {
            let candidateIndex = (safeCurrent + step) % controls.count
            let candidate = controls[candidateIndex]
            if let rejectedTrimmed, !rejectedTrimmed.isEmpty, candidate == rejectedTrimmed {
                continue
            }
            return (candidate, candidateIndex)
        }
        let fallbackIndex = (safeCurrent + 1) % controls.count
        return (controls[fallbackIndex], fallbackIndex)
    }

    /// Decides whether an `NSURLErrorDomain -1102` (HTTP 403) failure on Primary playback should
    /// immediately escalate to a full fresh iframe re-resolve instead of repeating identical
    /// reloads with already-rejected session headers/URLs.
    static func shouldEscalate403ToFullReResolve(
        isCollaps: Bool,
        hasIframeUrl: Bool,
        hasAutoFullReResolved: Bool,
        failedMirrorsCount: Int,
        hasUntriedMirror: Bool
    ) -> Bool {
        guard !isCollaps, hasIframeUrl, !hasAutoFullReResolved else { return false }
        return failedMirrorsCount >= 1 || !hasUntriedMirror
    }

    static func stallDecision(
        stallElapsed: TimeInterval,
        secondsSinceLastProxyTransfer: TimeInterval,
        bufferGrew: Bool,
        isConnected: Bool,
        stage1Sent: Bool,
        stage2Sent: Bool,
        hasMirrorAvailable: Bool,
        isCollaps: Bool
    ) -> StallRecoveryAction {
        guard isConnected, !bufferGrew else { return .wait }
        let proxyActivelyStreaming = secondsSinceLastProxyTransfer < 6.0

        if stallElapsed >= 5.0 && !stage1Sent && !proxyActivelyStreaming {
            return .nudgeEdgeAndPlay
        }
        if !isCollaps && stallElapsed >= 12.0 && !stage2Sent && !proxyActivelyStreaming {
            return .forceReconnectEdgeAndPlay
        }

        let proxyAppearsDead = stallElapsed >= 18.0 && secondsSinceLastProxyTransfer >= 10.0
        let hardCeilingReached = stallElapsed >= 35.0
        if proxyAppearsDead || hardCeilingReached {
            if !isCollaps && hasMirrorAvailable {
                return .switchMirror
            }
            return .fullReload
        }
        return .wait
    }
}
