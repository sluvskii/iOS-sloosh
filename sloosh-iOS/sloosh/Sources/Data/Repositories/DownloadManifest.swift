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

    enum CodingKeys: String, CodingKey {
        case itemId, segmentUrls, headers, keyUrl, localDirectory
        case entries, isSplitAudio, isFmp4, totalDuration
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
        totalDuration: Double = 0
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
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        itemId = try container.decode(String.self, forKey: .itemId)
        segmentUrls = try container.decodeIfPresent([URL].self, forKey: .segmentUrls) ?? []
        headers = try container.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        keyUrl = try container.decodeIfPresent(URL.self, forKey: .keyUrl)
        localDirectory = try container.decode(String.self, forKey: .localDirectory)
        isSplitAudio = try container.decodeIfPresent(Bool.self, forKey: .isSplitAudio) ?? false
        isFmp4 = try container.decodeIfPresent(Bool.self, forKey: .isFmp4) ?? false
        totalDuration = try container.decodeIfPresent(Double.self, forKey: .totalDuration) ?? 0

        if let decodedEntries = try container.decodeIfPresent([HlsDownloadPlaylistParser.ParsedSegment].self, forKey: .entries),
           !decodedEntries.isEmpty {
            entries = decodedEntries
        } else {
            entries = segmentUrls.enumerated().map { idx, url in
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
        }
    }
}
