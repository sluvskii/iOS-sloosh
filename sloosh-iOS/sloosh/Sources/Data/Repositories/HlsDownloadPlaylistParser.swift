import Foundation

/// Pure-Foundation HLS master & media playlist parser for offline downloads.
/// Supports muxed HLS, split video + `#EXT-X-MEDIA:TYPE=AUDIO` renditions,
/// multiple `#EXT-X-KEY` / `#EXT-X-MAP` tags, `BYTERANGE`, `MEDIA-SEQUENCE`, and `IV`.
enum HlsDownloadPlaylistParser {
    struct MasterSelection: Equatable {
        let videoPlaylistUrl: URL
        let audioPlaylistUrl: URL?
        let audioDisplayName: String?
        let selectedHeight: Int
        let selectedBandwidth: Double
        let streamInfAttributes: String?
    }

    struct ResourceDownload: Equatable, Codable {
        let fileName: String
        let url: URL
        let byteRangeStart: Int64?
        let byteRangeLength: Int64?
    }

    struct ParsedSegment: Equatable, Codable {
        let fileName: String
        let url: URL
        let trackKind: String // "muxed", "video", "audio"
        let duration: Double
        let mediaSequence: Int
        let initFileName: String?
        let keyFileName: String?
        let keyIvHex: String?
        let byteRangeStart: Int64?
        let byteRangeLength: Int64?
        let isDiscontinuity: Bool
    }

    struct ParsedMediaPlaylist: Equatable {
        let rewrittenPlaylist: String
        let segments: [ParsedSegment]
        let keys: [ResourceDownload]
        let initMaps: [ResourceDownload]
        let isFmp4: Bool
        let totalDuration: Double
    }

    // MARK: - Master Playlist Parsing

    private struct AudioRendition {
        let groupId: String
        let rawName: String?
        let language: String?
        let uri: URL
        let isDefault: Bool
        let ordinal: Int
    }

    private struct VideoVariant {
        let url: URL
        let height: Int
        let bandwidth: Double
        let audioGroupId: String?
        let rawAttributes: String
    }

    static func resolveMasterPlaylist(
        content: String,
        baseUrl: URL,
        targetHeight: Int,
        preferredVoiceName: String? = nil,
        availableVoices: [String] = []
    ) -> MasterSelection {
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        guard lines.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXT-X-STREAM-INF") }) else {
            return MasterSelection(
                videoPlaylistUrl: baseUrl.absoluteURL,
                audioPlaylistUrl: nil,
                audioDisplayName: preferredVoiceName,
                selectedHeight: 0,
                selectedBandwidth: 0,
                streamInfAttributes: nil
            )
        }

        // 1. Collect all non-failover `#EXT-X-MEDIA:TYPE=AUDIO` renditions per GROUP-ID
        var audioGroups: [String: [AudioRendition]] = [:]
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("#EXT-X-MEDIA:"), trimmed.contains("TYPE=AUDIO") else { continue }
            let groupId = extractQuotedAttribute(trimmed, key: "GROUP-ID") ?? "default"
            if groupId.lowercased().hasPrefix("failover-") { continue }
            guard let uriStr = extractQuotedAttribute(trimmed, key: "URI"), !uriStr.isEmpty,
                  let resolvedUri = resolveRelativeURL(uriStr, baseUrl: baseUrl) else { continue }

            let rawName = extractQuotedAttribute(trimmed, key: "NAME")
            let language = extractQuotedAttribute(trimmed, key: "LANGUAGE")
            let isDefault = trimmed.uppercased().contains("DEFAULT=YES")
            let ordinal = audioGroups[groupId, default: []].count
            audioGroups[groupId, default: []].append(AudioRendition(
                groupId: groupId,
                rawName: rawName,
                language: language,
                uri: resolvedUri,
                isDefault: isDefault,
                ordinal: ordinal
            ))
        }

        // 2. Collect playable `#EXT-X-STREAM-INF` variants (filtering failover, AV1, and >1080p when <=1080p exists)
        var allVariants: [VideoVariant] = []
        var pendingStreamInf: String? = nil
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            if trimmed.hasPrefix("#EXT-X-STREAM-INF:") {
                pendingStreamInf = trimmed
                continue
            }

            if let streamInf = pendingStreamInf, !trimmed.hasPrefix("#") {
                pendingStreamInf = nil
                let lowerInf = streamInf.lowercased()
                let lowerUri = trimmed.lowercased()

                let audioGroup = extractQuotedAttribute(streamInf, key: "AUDIO")
                if let audioGroup, audioGroup.lowercased().hasPrefix("failover-") {
                    continue
                }
                if lowerInf.contains("av01") || lowerInf.contains("codecs=\"av1") || lowerInf.contains("codecs='av1")
                    || lowerUri.contains("av01") || lowerUri.contains("_av1") || lowerUri.contains(".av1") {
                    continue
                }
                guard let variantUrl = resolveRelativeURL(trimmed, baseUrl: baseUrl) else { continue }

                var bandwidth: Double = 0
                if let bwStr = extractAttributeValue(streamInf, key: "BANDWIDTH"), let bw = Double(bwStr) {
                    bandwidth = bw
                } else if let avgStr = extractAttributeValue(streamInf, key: "AVERAGE-BANDWIDTH"), let bw = Double(avgStr) {
                    bandwidth = bw
                }

                var height = 0
                if let resStr = extractAttributeValue(streamInf, key: "RESOLUTION") {
                    let parts = resStr.lowercased().components(separatedBy: "x")
                    if parts.count == 2, let h = Int(parts[1]) {
                        height = h
                    }
                }
                if height == 0 {
                    height = extractHeight(from: trimmed)
                }

                let attrs = String(streamInf.dropFirst("#EXT-X-STREAM-INF:".count))
                allVariants.append(VideoVariant(
                    url: variantUrl,
                    height: height,
                    bandwidth: bandwidth,
                    audioGroupId: audioGroup,
                    rawAttributes: attrs
                ))
            }
        }

        guard !allVariants.isEmpty else {
            return MasterSelection(
                videoPlaylistUrl: baseUrl.absoluteURL,
                audioPlaylistUrl: nil,
                audioDisplayName: preferredVoiceName,
                selectedHeight: 0,
                selectedBandwidth: 0,
                streamInfAttributes: nil
            )
        }

        // Cap to <= 1080p when standard HD/SD options exist (same policy as PlayerView/PlaybackHlsRewriter)
        let cappedVariants = allVariants.filter { $0.height == 0 || $0.height <= 1080 }
        let pool = cappedVariants.isEmpty ? allVariants : cappedVariants

        let effectiveTargetHeight = targetHeight > 0 ? targetHeight : 1080

        let chosenVariant: VideoVariant = {
            let eligible = pool.filter { $0.height > 0 && $0.height <= effectiveTargetHeight }
            if let best = eligible.sorted(by: { a, b in
                if a.height != b.height { return a.height > b.height }
                return a.bandwidth > b.bandwidth
            }).first {
                return best
            }
            return pool.sorted(by: { a, b in
                if a.height > 0 && b.height > 0 {
                    let diffA = abs(a.height - effectiveTargetHeight)
                    let diffB = abs(b.height - effectiveTargetHeight)
                    if diffA != diffB { return diffA < diffB }
                } else if a.height > 0 || b.height > 0 {
                    return a.height > b.height
                }
                return a.bandwidth > b.bandwidth
            }).first!
        }()

        // 3. Resolve separate audio playlist if variant references an AUDIO group with external URIs
        var chosenAudioUrl: URL? = nil
        var chosenAudioName: String? = preferredVoiceName
        if let groupId = chosenVariant.audioGroupId,
           let renditions = audioGroups[groupId],
           !renditions.isEmpty {
            let picked = selectAudioRendition(
                in: renditions,
                preferredVoiceName: preferredVoiceName,
                availableVoices: availableVoices
            )
            chosenAudioUrl = picked.uri
            chosenAudioName = resolvedVoiceLabel(for: picked, totalInGroup: renditions.count, availableVoices: availableVoices)
                ?? preferredVoiceName
                ?? picked.rawName
        }

        return MasterSelection(
            videoPlaylistUrl: chosenVariant.url,
            audioPlaylistUrl: chosenAudioUrl,
            audioDisplayName: chosenAudioName,
            selectedHeight: chosenVariant.height,
            selectedBandwidth: chosenVariant.bandwidth,
            streamInfAttributes: chosenVariant.rawAttributes
        )
    }

    private static func selectAudioRendition(
        in renditions: [AudioRendition],
        preferredVoiceName: String?,
        availableVoices: [String]
    ) -> AudioRendition {
        guard renditions.count > 1 else { return renditions[0] }

        let labeled: [(rendition: AudioRendition, label: String)] = renditions.map { r in
            let label = resolvedVoiceLabel(for: r, totalInGroup: renditions.count, availableVoices: availableVoices)
                ?? r.rawName
                ?? ""
            return (r, label)
        }

        let selectable = labeled.filter { !isPlaceholderTrack($0.label) }
        let candidates = selectable.isEmpty ? labeled : selectable

        if let preferred = preferredVoiceName?.trimmingCharacters(in: .whitespacesAndNewlines), !preferred.isEmpty {
            if let exact = candidates.first(where: { normalizeVoice($0.label) == normalizeVoice(preferred) }) {
                return exact.rendition
            }
            if let fuzzy = candidates.first(where: {
                let lhs = normalizeVoice($0.label)
                let rhs = normalizeVoice(preferred)
                return !lhs.isEmpty && !rhs.isEmpty && (lhs.contains(rhs) || rhs.contains(lhs))
            }) {
                return fuzzy.rendition
            }
            if !availableVoices.isEmpty,
               let voiceIdx = availableVoices.firstIndex(where: {
                   let lhs = normalizeVoice($0)
                   let rhs = normalizeVoice(preferred)
                   return lhs == rhs || (!lhs.isEmpty && !rhs.isEmpty && (lhs.contains(rhs) || rhs.contains(lhs)))
               }),
               let byOrdinal = candidates.first(where: { $0.rendition.ordinal == voiceIdx }) {
                return byOrdinal.rendition
            }
        }

        return candidates.first(where: { $0.rendition.isDefault })?.rendition ?? candidates[0].rendition
    }

    private static func resolvedVoiceLabel(
        for rendition: AudioRendition,
        totalInGroup: Int,
        availableVoices: [String]
    ) -> String? {
        guard !availableVoices.isEmpty else { return rendition.rawName }
        let mappedIndex: Int? = {
            if availableVoices.count == totalInGroup {
                return rendition.ordinal
            }
            if let raw = rendition.rawName, let idx = trailingDigits(in: raw), idx >= 0, idx < availableVoices.count {
                return idx
            }
            return rendition.ordinal < availableVoices.count ? rendition.ordinal : nil
        }()
        guard let idx = mappedIndex else { return rendition.rawName }
        if let raw = rendition.rawName, !isGenericName(raw) {
            return raw
        }
        return availableVoices[idx]
    }

    // MARK: - Media Playlist Parsing

    static func parseMediaPlaylist(
        content: String,
        baseUrl: URL,
        trackKind: String,
        filePrefix: String,
        isCollaps: Bool = false
    ) -> ParsedMediaPlaylist {
        let filtered = PlaybackHlsRewriter.rewriteMediaPlaylist(
            content: content,
            baseUrl: baseUrl,
            isCollaps: isCollaps
        ) { $0 }

        let lines = filtered
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var mediaSequence = 0
        var hasExplicitInitMap = false
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                let str = trimmed.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count).trimmingCharacters(in: .whitespaces)
                if let seq = Int(str) { mediaSequence = seq }
            } else if trimmed.hasPrefix("#EXT-X-MAP:") {
                hasExplicitInitMap = true
            }
        }

        // Pre-scan first segment URL extension to choose .m4s vs .ts consistently
        var firstSegmentIsMp4 = false
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let pathOnly = trimmed.components(separatedBy: "?").first?.lowercased() ?? trimmed.lowercased()
            if pathOnly.hasSuffix(".m4s") || pathOnly.hasSuffix(".mp4") || pathOnly.hasSuffix(".m4a") || pathOnly.hasSuffix(".cmf") {
                firstSegmentIsMp4 = true
            }
            break
        }
        let isFmp4 = hasExplicitInitMap || firstSegmentIsMp4
        let segExt = isFmp4 ? "m4s" : "ts"

        var segments: [ParsedSegment] = []
        var keys: [ResourceDownload] = []
        var keyFileByUrl: [String: String] = [:]
        var initMaps: [ResourceDownload] = []
        var initFileBySpec: [String: String] = [:]

        var currentKeyFileName: String? = nil
        var currentKeyIvHex: String? = nil
        var currentInitFileName: String? = nil
        var pendingDuration: Double = 0
        var pendingDiscontinuity = false
        var pendingByteRange: (length: Int64, offset: Int64?)? = nil
        var runningByteRangeOffsetByUrl: [String: Int64] = [:]
        var totalDuration: Double = 0

        var rewrittenLines: [String] = []
        var seqCounter = mediaSequence

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                continue
            }

            if trimmed.hasPrefix("#EXT-X-KEY:") {
                if trimmed.uppercased().contains("METHOD=NONE") {
                    currentKeyFileName = nil
                    currentKeyIvHex = nil
                    rewrittenLines.append(trimmed)
                } else if let uriStr = extractQuotedAttribute(trimmed, key: "URI"), !uriStr.isEmpty,
                          let resolvedUrl = resolveRelativeURL(uriStr, baseUrl: baseUrl) {
                    let keyLookup = resolvedUrl.absoluteString
                    let localKeyName: String
                    if let existing = keyFileByUrl[keyLookup] {
                        localKeyName = existing
                    } else {
                        localKeyName = "\(filePrefix)key_\(keys.count).bin"
                        keyFileByUrl[keyLookup] = localKeyName
                        keys.append(ResourceDownload(fileName: localKeyName, url: resolvedUrl, byteRangeStart: nil, byteRangeLength: nil))
                    }
                    currentKeyFileName = localKeyName
                    currentKeyIvHex = extractAttributeValue(trimmed, key: "IV")
                    rewrittenLines.append(replaceQuotedURI(in: trimmed, with: localKeyName))
                } else {
                    rewrittenLines.append(trimmed)
                }
                continue
            }

            if trimmed.hasPrefix("#EXT-X-MAP:") {
                if let uriStr = extractQuotedAttribute(trimmed, key: "URI"), !uriStr.isEmpty,
                   let resolvedUrl = resolveRelativeURL(uriStr, baseUrl: baseUrl) {
                    let mapRange = extractQuotedAttribute(trimmed, key: "BYTERANGE").flatMap(parseByteRange)
                    let specKey = "\(resolvedUrl.absoluteString)|\(mapRange?.offset ?? -1)|\(mapRange?.length ?? -1)"
                    let localInitName: String
                    if let existing = initFileBySpec[specKey] {
                        localInitName = existing
                    } else {
                        localInitName = "\(filePrefix)init_\(initMaps.count).mp4"
                        initFileBySpec[specKey] = localInitName
                        initMaps.append(ResourceDownload(
                            fileName: localInitName,
                            url: resolvedUrl,
                            byteRangeStart: mapRange?.offset ?? (mapRange != nil ? 0 : nil),
                            byteRangeLength: mapRange?.length
                        ))
                    }
                    currentInitFileName = localInitName
                    // Local init file is already sliced to its exact byte range, so strip BYTERANGE attribute
                    rewrittenLines.append("#EXT-X-MAP:URI=\"\(localInitName)\"")
                } else {
                    rewrittenLines.append(trimmed)
                }
                continue
            }

            if trimmed.hasPrefix("#EXT-X-BYTERANGE:") {
                let spec = String(trimmed.dropFirst("#EXT-X-BYTERANGE:".count)).trimmingCharacters(in: .whitespaces)
                pendingByteRange = parseByteRange(spec)
                // Omit from rewritten local playlist because each downloaded segment is stored as an individual file
                continue
            }

            if trimmed.hasPrefix("#EXTINF:") {
                let after = trimmed.dropFirst("#EXTINF:".count)
                let durStr = after.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
                pendingDuration = Double(durStr.trimmingCharacters(in: .whitespaces)) ?? 0
                rewrittenLines.append(trimmed)
                continue
            }

            if trimmed == "#EXT-X-DISCONTINUITY" {
                pendingDiscontinuity = true
                rewrittenLines.append(trimmed)
                continue
            }

            if trimmed.hasPrefix("#") {
                rewrittenLines.append(trimmed)
                continue
            }

            // Media segment URI line
            guard let resolvedUrl = resolveRelativeURL(trimmed, baseUrl: baseUrl) else {
                continue
            }

            var brStart: Int64? = nil
            var brLength: Int64? = nil
            if let br = pendingByteRange {
                let urlKey = resolvedUrl.absoluteString
                let start = br.offset ?? (runningByteRangeOffsetByUrl[urlKey] ?? 0)
                brStart = start
                brLength = br.length
                runningByteRangeOffsetByUrl[urlKey] = start + br.length
                pendingByteRange = nil
            }

            let segIndex = segments.count
            let segFileName = "\(filePrefix)seg_\(segIndex).\(segExt)"
            segments.append(ParsedSegment(
                fileName: segFileName,
                url: resolvedUrl,
                trackKind: trackKind,
                duration: pendingDuration,
                mediaSequence: seqCounter,
                initFileName: currentInitFileName,
                keyFileName: currentKeyFileName,
                keyIvHex: currentKeyIvHex,
                byteRangeStart: brStart,
                byteRangeLength: brLength,
                isDiscontinuity: pendingDiscontinuity
            ))
            totalDuration += pendingDuration
            pendingDuration = 0
            pendingDiscontinuity = false
            seqCounter += 1

            rewrittenLines.append(segFileName)
        }

        return ParsedMediaPlaylist(
            rewrittenPlaylist: rewrittenLines.joined(separator: "\n"),
            segments: segments,
            keys: keys,
            initMaps: initMaps,
            isFmp4: isFmp4,
            totalDuration: totalDuration
        )
    }

    static func buildLocalMasterPlaylist(
        videoPlaylistName: String,
        audioPlaylistName: String,
        audioName: String?,
        bandwidth: Double
    ) -> String {
        let safeAudioName = (audioName?.isEmpty == false ? audioName! : "Русский")
            .replacingOccurrences(of: "\"", with: "'")
        let bw = max(1_000_000, Int(bandwidth))
        return """
        #EXTM3U
        #EXT-X-VERSION:6
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="\(safeAudioName)",DEFAULT=YES,AUTOSELECT=YES,URI="\(audioPlaylistName)"
        #EXT-X-STREAM-INF:BANDWIDTH=\(bw),AUDIO="audio0"
        \(videoPlaylistName)
        """
    }

    // MARK: - Failover Host Extraction & Segment Recovery Planning

    static let collapsDefaultFailoverHosts: [String] = [
        "x-bc.interkh.com",
        "hye1eaipby4w.interkh.com",
        "cdnr.interkh.com",
        "fzgbzcajzbbb.interkh.com",
        "ghzbfjzbazc.interkh.com"
    ]

    struct SegmentRecoveryAttempt: Equatable {
        let url: URL
        let host: String
        let stripRefererOrigin: Bool
        let delayMs: Int
    }

    /// Collects deduplicated failover CDN hosts from master playlist failover groups,
    /// mirror variant URLs, and known Collaps edge mirrors when applicable.
    static func collectFailoverHosts(
        masterContent: String,
        primaryHost: String?,
        mirrorUrls: [String] = [],
        isCollaps: Bool
    ) -> [String] {
        var hosts: [String] = []
        let primaryLower = primaryHost?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        func appendHost(_ raw: String?) {
            guard let h = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !h.isEmpty,
                  h != "127.0.0.1",
                  h != primaryLower else {
                return
            }
            if !hosts.contains(h) {
                hosts.append(h)
            }
        }

        for h in PlaybackHlsRewriter.extractFailoverHosts(from: masterContent, primaryHost: primaryHost) {
            appendHost(h)
        }
        for mirror in mirrorUrls {
            if let host = URL(string: mirror)?.host {
                appendHost(host)
            }
        }
        if isCollaps || (primaryLower?.contains("interkh") == true) {
            for h in collapsDefaultFailoverHosts {
                appendHost(h)
            }
        }
        return hosts
    }

    /// Rewrites `url`'s host to `targetHost` while preserving scheme, path, and query tokens.
    static func replacingHost(in url: URL, with targetHost: String) -> URL? {
        let cleanHost = targetHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanHost.isEmpty,
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        if comps.host?.lowercased() == cleanHost {
            return url
        }
        comps.host = cleanHost
        return comps.url
    }

    /// Builds an ordered recovery plan for a failed HLS segment:
    /// 1) Alternate failover CDN hosts first (bypassing broken/404 edge nodes),
    /// 2) Header-stripped retry (`Referer`/`Origin` omitted),
    /// 3) Paced fresh-connection retries on the original host (fresh round-robin DNS).
    static func buildSegmentRecoveryPlan(
        originalUrl: URL,
        failedHost: String?,
        failoverHosts: [String],
        isCollaps: Bool
    ) -> [SegmentRecoveryAttempt] {
        let originalHost = originalUrl.host?.lowercased() ?? ""
        let failedLower = failedHost?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? originalHost

        var candidateHosts: [String] = []
        func addHost(_ h: String?) {
            guard let clean = h?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !clean.isEmpty,
                  clean != "127.0.0.1" else {
                return
            }
            if !candidateHosts.contains(clean) {
                candidateHosts.append(clean)
            }
        }

        for h in failoverHosts { addHost(h) }
        if isCollaps || originalHost.contains("interkh") {
            for h in collapsDefaultFailoverHosts { addHost(h) }
        }
        addHost(originalHost)

        let alternateHosts = candidateHosts.filter { $0 != failedLower }
        var plan: [SegmentRecoveryAttempt] = []

        // 1. Try alternate CDN hosts immediately (bypassing the edge node that returned 404/5xx/0B)
        for (idx, host) in alternateHosts.prefix(5).enumerated() {
            if let swapped = replacingHost(in: originalUrl, with: host) {
                plan.append(SegmentRecoveryAttempt(
                    url: swapped,
                    host: host,
                    stripRefererOrigin: false,
                    delayMs: idx == 0 ? 0 : 180
                ))
            }
        }

        // 2. Try stripping Referer/Origin on the best alternate host (or original host if none)
        if let stripHost = alternateHosts.first ?? (originalHost.isEmpty ? nil : originalHost),
           let stripUrl = replacingHost(in: originalUrl, with: stripHost) {
            plan.append(SegmentRecoveryAttempt(
                url: stripUrl,
                host: stripHost,
                stripRefererOrigin: true,
                delayMs: 250
            ))
        }

        // 3. Paced fresh-connection retry on original host (allows round-robin DNS to pick another edge IP)
        if !originalHost.isEmpty {
            plan.append(SegmentRecoveryAttempt(
                url: originalUrl,
                host: originalHost,
                stripRefererOrigin: false,
                delayMs: alternateHosts.isEmpty ? 500 : 600
            ))
            if alternateHosts.isEmpty {
                plan.append(SegmentRecoveryAttempt(
                    url: originalUrl,
                    host: originalHost,
                    stripRefererOrigin: false,
                    delayMs: 1200
                ))
            }
        }

        return Array(plan.prefix(8))
    }

    // MARK: - Helpers

    static func resolveRelativeURL(_ rawUri: String, baseUrl: URL) -> URL? {
        let trimmed = rawUri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return URL(string: trimmed)
        }
        var comps = URLComponents(url: baseUrl, resolvingAgainstBaseURL: true)
        comps?.query = nil
        let cleanBase = comps?.url ?? baseUrl
        return URL(string: trimmed, relativeTo: cleanBase)?.absoluteURL
    }

    static func extractQuotedAttribute(_ line: String, key: String) -> String? {
        let pattern = "(?:^|:|,|\\s)\(NSRegularExpression.escapedPattern(for: key))=\"([^\"]*)\""
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: line) else {
            return nil
        }
        return String(line[range])
    }

    static func extractAttributeValue(_ line: String, key: String) -> String? {
        if let quoted = extractQuotedAttribute(line, key: key) {
            return quoted
        }
        let pattern = "(?:^|:|,|\\s)\(NSRegularExpression.escapedPattern(for: key))=([^,\\s]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: line) else {
            return nil
        }
        return String(line[range])
    }

    static func replaceQuotedURI(in line: String, with newUri: String) -> String {
        guard let range = line.range(of: #"URI="([^"]+)""#, options: .regularExpression) else {
            return line
        }
        var copy = line
        copy.replaceSubrange(range, with: "URI=\"\(newUri)\"")
        return copy
    }

    static func parseByteRange(_ spec: String) -> (length: Int64, offset: Int64?)? {
        let clean = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = clean.split(separator: "@", maxSplits: 1)
        guard let lenStr = parts.first, let len = Int64(lenStr), len > 0 else { return nil }
        let offset = parts.count > 1 ? Int64(parts[1]) : nil
        return (len, offset)
    }

    static func extractHeight(from urlString: String) -> Int {
        let pathWithoutQuery = urlString.components(separatedBy: "?").first?.lowercased() ?? urlString.lowercased()
        let pattern = #"(?:^|[/._\-])(2160|1440|1080|720|480|360|240)(?:p)?(?:\.m3u8|[/._\-]|$)"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
           let match = regex.firstMatch(in: pathWithoutQuery, range: NSRange(pathWithoutQuery.startIndex..., in: pathWithoutQuery)),
           match.numberOfRanges >= 2,
           let range = Range(match.range(at: 1), in: pathWithoutQuery),
           let height = Int(pathWithoutQuery[range]) {
            return height
        }
        return 0
    }

    private static func normalizeVoice(_ value: String) -> String {
        value.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    private static func isPlaceholderTrack(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "delete" || lower.hasPrefix("дорожка ") || lower == "track"
    }

    private static func isGenericName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.range(of: #"^(rus|eng|ukr|kaz|fin|ger|fre|spa|ita|audio|track|sound|a)\d*$"#, options: .regularExpression) != nil
    }

    private static func trailingDigits(in name: String) -> Int? {
        let digits = name.reversed().prefix(while: { $0.isNumber }).reversed()
        guard !digits.isEmpty else { return nil }
        return Int(String(digits))
    }
}
