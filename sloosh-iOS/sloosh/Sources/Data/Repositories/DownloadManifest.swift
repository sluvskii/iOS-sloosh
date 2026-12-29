import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct DownloadManifest: Codable {
    let itemId: String
    let segmentUrls: [URL]
    var headers: [String: String]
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


/// Disk, not the delegate index cache, is authoritative for an offline HLS package.
enum OfflineHLSPackage {
    enum Invalid: Error { case file, playlist, incomplete }

    static func commitSegment(from temp: URL, to destination: URL, expectedSize: Int64) throws {
        let fm = FileManager.default
        guard expectedSize > 0 else { throw Invalid.file }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard regularSize(temp) == expectedSize else { throw Invalid.file }
        // POSIX rename atomically replaces a sibling on the same volume. On
        // another volume, stage a checked copy next to the destination first.
        if rename(temp.path, destination.path) != 0 {
            let code = errno
            guard code == EXDEV else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            let stage = destination.deletingLastPathComponent()
                .appendingPathComponent(".segment-" + UUID().uuidString)
            defer { try? fm.removeItem(at: stage) }
            try fm.copyItem(at: temp, to: stage)
            guard regularSize(stage) == expectedSize else { throw Invalid.file }
            guard rename(stage.path, destination.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        guard regularSize(destination) == expectedSize else { throw Invalid.file }
    }

    private static func regularSize(_ url: URL) -> Int64? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              a[.type] as? FileAttributeType == .typeRegular else { return nil }
        return (a[.size] as? NSNumber)?.int64Value
    }

    /// The app writes flat, local-only playlists. Check actual referenced tracks, segments, keys
    /// and maps as well as the expected manifest, so neither a truncated playlist nor a
    /// partially written package can earn a completion notification.
    static func validate(directory: URL, manifest: DownloadManifest?) throws {
        var seen = Set<String>(), active = Set<String>(), media = Set<String>()
        func member(_ name: String) throws -> URL {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
                  !name.contains("\\"), !name.contains(":") else { throw Invalid.file }
            let url = directory.appendingPathComponent(name)
            guard (regularSize(url) ?? 0) > 0 else { throw Invalid.file }
            return url
        }
        func scan(_ name: String) throws {
            if seen.contains(name) { return }
            guard active.insert(name).inserted, active.count <= 3 else { throw Invalid.playlist }
            defer { active.remove(name) }
            let url = try member(name)
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard lines.first == "#EXTM3U" else { throw Invalid.playlist }
            var playableEntries = 0
            for line in lines.dropFirst() {
                if line.hasPrefix("#") {
                    if let start = line.range(of: "URI=\"") {
                        let rest = line[start.upperBound...]
                        guard let end = rest.firstIndex(of: "\"") else { throw Invalid.playlist }
                        let local = String(rest[..<end])
                        if local.lowercased().hasSuffix(".m3u8") { try scan(local) }
                        else {
                            let path = try member(local)
                            if line.hasPrefix("#EXT-X-KEY:"), regularSize(path) != 16 { throw Invalid.file }
                        }
                    }
                } else {
                    if line.lowercased().hasSuffix(".m3u8") { try scan(line) }
                    else { _ = try member(line); media.insert(line) }
                    playableEntries += 1
                }
            }
            guard playableEntries > 0 else { throw Invalid.playlist }
            seen.insert(name)
        }
        try scan("local.m3u8")
        guard !media.isEmpty else { throw Invalid.incomplete }
        if let m = manifest {
            guard !m.entries.isEmpty, Set(m.entries.map(\.fileName)) == media else { throw Invalid.incomplete }
            if m.isSplitAudio && (!seen.contains("video.m3u8") || !seen.contains("audio.m3u8")) {
                throw Invalid.incomplete
            }
            for entry in m.entries {
                let seg = try member(entry.fileName)
                if let length = entry.byteRangeLength, length > 0, regularSize(seg) != length { throw Invalid.file }
                if let key = entry.keyFileName, regularSize(try member(key)) != 16 { throw Invalid.file }
                if let map = entry.initFileName { _ = try member(map) }
            }
        }
    }
}
