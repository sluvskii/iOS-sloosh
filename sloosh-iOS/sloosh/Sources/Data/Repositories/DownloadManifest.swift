import Foundation

struct DownloadManifest: Codable {
    let itemId: String
    let segmentUrls: [URL]
    let headers: [String: String]
    let keyUrl: URL?
    let localDirectory: String
    let entries: [HlsDownloadPlaylistParser.ParsedSegment]
    let isSplitAudio: Bool
    let isFmp4: Bool
    let totalDuration: Double
    let sourceOrigin: String
    let failoverHosts: [String]
    let isCollaps: Bool

    enum CodingKeys: String, CodingKey {
        case itemId, segmentUrls, headers, keyUrl, localDirectory
        case entries, isSplitAudio, isFmp4, totalDuration
        case sourceOrigin, failoverHosts, isCollaps
    }

    init(
        itemId: String,
        segmentUrls: [URL],
        headers: [String: String],
        keyUrl: URL?,
        localDirectory: String,
        entries: [HlsDownloadPlaylistParser.ParsedSegment] = [],
        isSplitAudio: Bool = false,
        isFmp4: Bool = false,
        totalDuration: Double = 0,
        sourceOrigin: String = "unknown",
        failoverHosts: [String] = [],
        isCollaps: Bool = false
    ) {
        self.itemId = itemId
        self.segmentUrls = segmentUrls
        self.headers = headers
        self.keyUrl = keyUrl
        self.localDirectory = localDirectory
        if entries.isEmpty && !segmentUrls.isEmpty {
            self.entries = segmentUrls.enumerated().map { idx, url in
                HlsDownloadPlaylistParser.ParsedSegment(
                    fileName: "segment_\(idx).ts",
                    url: url,
                    trackKind: "muxed",
                    duration: 0,
                    mediaSequence: idx,
                    initFileName: nil,
                    keyFileName: keyUrl != nil ? "key.bin" : nil,
                    keyIvHex: nil,
                    byteRangeStart: nil,
                    byteRangeLength: nil,
                    isDiscontinuity: false
                )
            }
        } else {
            self.entries = entries
        }
        self.isSplitAudio = isSplitAudio
        self.isFmp4 = isFmp4
        self.totalDuration = totalDuration
        self.sourceOrigin = sourceOrigin
        self.failoverHosts = failoverHosts
        self.isCollaps = isCollaps
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSegmentUrls = try container.decodeIfPresent([URL].self, forKey: .segmentUrls) ?? []
        let decodedKeyUrl = try container.decodeIfPresent(URL.self, forKey: .keyUrl)
        let decodedHeaders = try container.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        itemId = try container.decode(String.self, forKey: .itemId)
        segmentUrls = decodedSegmentUrls
        headers = decodedHeaders
        keyUrl = decodedKeyUrl
        localDirectory = try container.decode(String.self, forKey: .localDirectory)
        isSplitAudio = try container.decodeIfPresent(Bool.self, forKey: .isSplitAudio) ?? false
        isFmp4 = try container.decodeIfPresent(Bool.self, forKey: .isFmp4) ?? false
        totalDuration = try container.decodeIfPresent(Double.self, forKey: .totalDuration) ?? 0
        sourceOrigin = try container.decodeIfPresent(String.self, forKey: .sourceOrigin) ?? "unknown"
        failoverHosts = try container.decodeIfPresent([String].self, forKey: .failoverHosts) ?? []

        let decodedEntries: [HlsDownloadPlaylistParser.ParsedSegment]
        if let rawEntries = try container.decodeIfPresent([HlsDownloadPlaylistParser.ParsedSegment].self, forKey: .entries),
           !rawEntries.isEmpty {
            decodedEntries = rawEntries
        } else {
            decodedEntries = decodedSegmentUrls.enumerated().map { idx, url in
                HlsDownloadPlaylistParser.ParsedSegment(
                    fileName: "segment_\(idx).ts",
                    url: url,
                    trackKind: "muxed",
                    duration: 0,
                    mediaSequence: idx,
                    initFileName: nil,
                    keyFileName: decodedKeyUrl != nil ? "key.bin" : nil,
                    keyIvHex: nil,
                    byteRangeStart: nil,
                    byteRangeLength: nil,
                    isDiscontinuity: false
                )
            }
        }
        entries = decodedEntries

        if let explicitCollaps = try container.decodeIfPresent(Bool.self, forKey: .isCollaps) {
            isCollaps = explicitCollaps
        } else {
            let refererIsCollaps = decodedHeaders.contains { k, v in
                k.lowercased() == "referer" && v.lowercased().contains("kinokrad")
            }
            let hostIsCollaps = decodedEntries.first?.url.host?.lowercased().contains("interkh") == true
            isCollaps = refererIsCollaps || hostIsCollaps
        }
    }

    /// Returns `true` when already-downloaded segment files on disk can be safely reused
    /// across a token refresh (same stream source, segment count, and container layout).
    func isCompatible(with other: DownloadManifest) -> Bool {
        guard entries.count == other.entries.count,
              isSplitAudio == other.isSplitAudio,
              isFmp4 == other.isFmp4 else {
            return false
        }
        if sourceOrigin != "unknown" && other.sourceOrigin != "unknown" && sourceOrigin != other.sourceOrigin {
            return false
        }
        let myAudioCount = entries.reduce(0) { $0 + ($1.trackKind == "audio" ? 1 : 0) }
        let otherAudioCount = other.entries.reduce(0) { $0 + ($1.trackKind == "audio" ? 1 : 0) }
        guard myAudioCount == otherAudioCount else {
            return false
        }
        return true
    }
}
