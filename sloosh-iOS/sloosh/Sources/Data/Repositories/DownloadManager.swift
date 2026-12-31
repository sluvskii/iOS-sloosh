import Foundation
import Combine
import UIKit
import AVFoundation
import Photos
import CommonCrypto

enum DownloadStatus: String, Codable {
    case pending
    case downloading
    case completed
    case failed
    case paused
}

struct DownloadItem: Identifiable, Codable, Equatable {
    let id: String
    let kpId: Int
    let title: String
    let season: Int?
    let episode: Int?
    let episodeTitle: String?
    let mediaType: String
    let posterUrl: String?
    let localDirectory: String
    var localPlayableFileName: String
    var progress: Double
    var status: DownloadStatus
    var downloadedBytes: Int64?
    var totalBytes: Int64?
    let translationName: String?
    var iframeUrl: String
    var directStreamUrl: String?
    var customHeaders: [String: String]?
    var availableVoices: [String]?
    var preferredQuality: VideoQualityPreference
    let addedAt: Date
    var errorMessage: String?

    enum CodingKeys: String, CodingKey {
        case id, kpId, title, season, episode, episodeTitle, mediaType, posterUrl
        case localDirectory, localPlayableFileName, progress, status
        case downloadedBytes, totalBytes, translationName, iframeUrl
        case directStreamUrl, customHeaders, availableVoices
        case preferredQuality, addedAt, errorMessage
    }

    init(
        id: String,
        kpId: Int,
        title: String,
        season: Int?,
        episode: Int?,
        episodeTitle: String?,
        mediaType: String,
        posterUrl: String?,
        localDirectory: String,
        localPlayableFileName: String,
        progress: Double,
        status: DownloadStatus,
        downloadedBytes: Int64?,
        totalBytes: Int64?,
        translationName: String?,
        iframeUrl: String,
        preferredQuality: VideoQualityPreference = .q1080,
        directStreamUrl: String? = nil,
        customHeaders: [String: String]? = nil,
        availableVoices: [String]? = nil,
        addedAt: Date
    ) {
        self.id = id; self.kpId = kpId; self.title = title; self.season = season; self.episode = episode
        self.episodeTitle = episodeTitle; self.mediaType = mediaType; self.posterUrl = posterUrl
        self.localDirectory = localDirectory; self.localPlayableFileName = localPlayableFileName
        self.progress = progress; self.status = status; self.downloadedBytes = downloadedBytes; self.totalBytes = totalBytes
        self.translationName = translationName; self.iframeUrl = iframeUrl
        self.preferredQuality = preferredQuality; self.directStreamUrl = directStreamUrl
        self.customHeaders = customHeaders; self.availableVoices = availableVoices
        self.addedAt = addedAt; self.errorMessage = nil
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        kpId = try container.decode(Int.self, forKey: .kpId)
        title = try container.decode(String.self, forKey: .title)
        season = try container.decodeIfPresent(Int.self, forKey: .season)
        episode = try container.decodeIfPresent(Int.self, forKey: .episode)
        episodeTitle = try container.decodeIfPresent(String.self, forKey: .episodeTitle)
        mediaType = try container.decode(String.self, forKey: .mediaType)
        posterUrl = try container.decodeIfPresent(String.self, forKey: .posterUrl)
        localDirectory = try container.decode(String.self, forKey: .localDirectory)
        localPlayableFileName = try container.decode(String.self, forKey: .localPlayableFileName)
        progress = try container.decode(Double.self, forKey: .progress)
        status = try container.decode(DownloadStatus.self, forKey: .status)
        downloadedBytes = try container.decodeIfPresent(Int64.self, forKey: .downloadedBytes)
        totalBytes = try container.decodeIfPresent(Int64.self, forKey: .totalBytes)
        translationName = try container.decodeIfPresent(String.self, forKey: .translationName)
        iframeUrl = try container.decode(String.self, forKey: .iframeUrl)
        directStreamUrl = try container.decodeIfPresent(String.self, forKey: .directStreamUrl)
        customHeaders = try container.decodeIfPresent([String: String].self, forKey: .customHeaders)
        availableVoices = try container.decodeIfPresent([String].self, forKey: .availableVoices)
        preferredQuality = try container.decodeIfPresent(VideoQualityPreference.self, forKey: .preferredQuality) ?? .q1080
        addedAt = try container.decode(Date.self, forKey: .addedAt)
        errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
    }

    var localPlayableUrl: URL? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let dirUrl = docs.appendingPathComponent(localDirectory)
        let mp4Url = dirUrl.appendingPathComponent("video.mp4")
        if FileManager.default.fileExists(atPath: mp4Url.path) {
            return mp4Url
        }

        let namedFileUrl = dirUrl.appendingPathComponent(localPlayableFileName)
        if localPlayableFileName.hasSuffix(".mp4") && FileManager.default.fileExists(atPath: namedFileUrl.path) {
            return namedFileUrl
        }

        let port = HlsProxyServer.shared.port.rawValue
        let m3u8Url = dirUrl.appendingPathComponent("local.m3u8")
        if FileManager.default.fileExists(atPath: m3u8Url.path) {
            let relative = "\(localDirectory)/local.m3u8"
            guard let encoded = relative.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
            return URL(string: "http://127.0.0.1:\(port)/local/\(encoded)")
        }

        let fallbackNamed = dirUrl.appendingPathComponent(localPlayableFileName)
        if FileManager.default.fileExists(atPath: fallbackNamed.path) {
            let relative = "\(localDirectory)/\(localPlayableFileName)"
            guard let encoded = relative.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
            return URL(string: "http://127.0.0.1:\(port)/local/\(encoded)")
        }

        return nil
    }

    var localPosterUrl: URL? {
        guard posterUrl != nil else { return nil }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent(localDirectory).appendingPathComponent("poster.jpg")
    }

    var sizeString: String {
        guard let total = totalBytes, total > 0 else { return "" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file

        if total > 100_000 {
            if status == .completed {
                return formatter.string(fromByteCount: total)
            } else {
                let downloaded = downloadedBytes ?? 0
                return "\(formatter.string(fromByteCount: downloaded)) / \(formatter.string(fromByteCount: total))"
            }
        } else {
            let current = downloadedBytes ?? 0
            if status == .completed {
                return ""
            }
            return "\(current) / \(total) сегм."
        }
    }
}

@MainActor
final class DownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate, URLSessionTaskDelegate {
    static let shared = DownloadManager()

    @Published private(set) var downloads: [DownloadItem] = []
    @Published private(set) var assemblingItemIds = Set<String>()

    private let saveKey = "sloosh_downloads"
    private let dataStore = JSONDataStore<[DownloadItem]>(fileName: "downloads")

    private var session: URLSession!
    private var activeManifests: [String: DownloadManifest] = [:]
    private var downloadedSegmentsCache: [String: Set<Int>] = [:]
    private var preparingItemIds = Set<String>()
    private var recoveringSegmentsByItem: [String: Set<Int>] = [:]
    private var preferredHostByItem: [String: String] = [:]
    private var reResolveAttemptsByItem: [String: Int] = [:]
    private var synthesizedSegmentsByItem: [String: Int] = [:]
    private var activeEdgeSessions: [String: AllohaEdgeSessionManager] = [:]

    private let concurrencyLimit = 4
    private let maxReResolveAttempts = 2

    private lazy var defaultSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        let delegate = TrustAllSessionDelegate()
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }()

    /// Fresh ephemeral session used for failover CDN retries so we never reuse
    /// a pinned/poisoned HTTP/2 edge connection from the background URLSession.
    private lazy var recoverySession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpMaximumConnectionsPerHost = 4
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let delegate = TrustAllSessionDelegate()
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }()

    var backgroundCompletionHandler: (() -> Void)?

    private var isRecalculatingDiskSizes = false

    private override init() {
        super.init()

        let config = URLSessionConfiguration.background(withIdentifier: "com.sloosh.downloads.bg")
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: queue)

        loadDownloads()
        recalculateDiskSizesInBackground()
    }

    func recalculateDiskSizesInBackground() {
        guard !isRecalculatingDiskSizes else { return }
        isRecalculatingDiskSizes = true

        Task.detached(priority: .background) {
            defer {
                Task { @MainActor in
                    DownloadManager.shared.isRecalculatingDiskSizes = false
                }
            }
            let fm = FileManager.default
            guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }

            let currentDownloads = await MainActor.run { DownloadManager.shared.downloads }
            var updatedSizes: [String: (size: Int64, fileName: String)] = [:]

            for item in currentDownloads where item.status == .completed {
                let taskDir = docs.appendingPathComponent(item.localDirectory)
                let finalMp4 = taskDir.appendingPathComponent("video.mp4")

                if fm.fileExists(atPath: finalMp4.path) {
                    let container = OfflineMediaRemuxer.inspectContainer(at: finalMp4)
                    switch container {
                    case .standardMp4:
                        if let attrs = try? fm.attributesOfItem(atPath: finalMp4.path),
                           let s = attrs[.size] as? Int64, s > 0,
                           (item.totalBytes != s || item.localPlayableFileName != "video.mp4") {
                            updatedSizes[item.id] = (s, "video.mp4")
                        }
                    case .fragmentedMp4(hasMoov: true), .mpegTS:
                        // Auto-repair legacy raw-stitched fMP4 / raw-TS video.mp4 silently in background
                        if !fm.fileExists(atPath: taskDir.appendingPathComponent(".repair_attempted").path) {
                            AppDiagnostics.shared.log("[DownloadManager] Legacy broken video.mp4 detected (\(container)); attempting auto-repair...")
                            await DownloadManager.shared.finalizeAndAssembleMP4(for: item.id, silent: true)
                        }
                    case .fragmentedMp4(hasMoov: false), .unknown:
                        AppDiagnostics.shared.log("[DownloadManager] Unplayable video.mp4 detected: \(container)")
                        if fm.fileExists(atPath: taskDir.appendingPathComponent("local.m3u8").path) {
                            try? fm.removeItem(at: finalMp4)
                            let files = (try? fm.contentsOfDirectory(atPath: taskDir.path)) ?? []
                            let totalDisk = Self.directorySizeBytes(in: taskDir, files: files)
                            if totalDisk > 0 {
                                updatedSizes[item.id] = (totalDisk, "local.m3u8")
                            }
                        }
                    }
                } else if let files = try? fm.contentsOfDirectory(atPath: taskDir.path),
                          files.contains(where: { Self.isSegmentFileName($0) }) {
                    let remuxMarker = taskDir.appendingPathComponent(".remux_attempted")
                    if !fm.fileExists(atPath: remuxMarker.path) {
                        await DownloadManager.shared.finalizeAndAssembleMP4(for: item.id, silent: true)
                    }
                    if !fm.fileExists(atPath: finalMp4.path) {
                        let refreshedFiles = (try? fm.contentsOfDirectory(atPath: taskDir.path)) ?? files
                        let totalDisk = Self.directorySizeBytes(in: taskDir, files: refreshedFiles)
                        let playableName = fm.fileExists(atPath: taskDir.appendingPathComponent("local.m3u8").path)
                            ? "local.m3u8"
                            : item.localPlayableFileName
                        if totalDisk > 0 && (item.totalBytes != totalDisk || item.localPlayableFileName != playableName) {
                            updatedSizes[item.id] = (totalDisk, playableName)
                        }
                    }
                } else if let files = try? fm.contentsOfDirectory(atPath: taskDir.path), !files.isEmpty {
                    let totalDisk = Self.directorySizeBytes(in: taskDir, files: files)
                    let playableName = files.first(where: { $0.hasSuffix(".mp4") }) ?? item.localPlayableFileName
                    if totalDisk > 0 && item.totalBytes != totalDisk {
                        updatedSizes[item.id] = (totalDisk, playableName)
                    }
                }
            }

            if !updatedSizes.isEmpty {
                let finalSizes = updatedSizes
                await MainActor.run {
                    for (id, info) in finalSizes {
                        DownloadManager.shared.updateItem(id: id) {
                            $0.localPlayableFileName = info.fileName
                            $0.downloadedBytes = info.size
                            $0.totalBytes = info.size
                        }
                    }
                }
            }
        }
    }

    private nonisolated static func isSegmentFileName(_ name: String) -> Bool {
        name.hasPrefix("segment_") || name.hasPrefix("v_seg_") || name.hasPrefix("a_seg_")
    }

    private nonisolated static func directorySizeBytes(in dir: URL, files: [String]) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for f in files where !f.hasPrefix(".") {
            if let attrs = try? fm.attributesOfItem(atPath: dir.appendingPathComponent(f).path),
               let s = attrs[.size] as? Int64 {
                total += s
            }
        }
        return total
    }

    private func loadDownloads() {
        if let data = UserDefaults.standard.data(forKey: saveKey),
           let list = try? JSONDecoder().decode([DownloadItem].self, from: data) {
            self.downloads = processLoadedDownloads(list)
            dataStore.save(self.downloads)
            UserDefaults.standard.removeObject(forKey: saveKey)
        } else {
            let list = dataStore.load(defaultValue: [])
            self.downloads = processLoadedDownloads(list)
        }

        for item in downloads where item.status == .downloading || item.status == .pending {
            resumeDownload(id: item.id)
        }
    }

    private func processLoadedDownloads(_ list: [DownloadItem]) -> [DownloadItem] {
        list.map { item in
            if item.status == .downloading || item.status == .pending {
                var updated = item
                updated.status = .paused
                return updated
            }
            return item
        }
    }

    private func saveDownloads() {
        dataStore.save(downloads)
    }

    func isDownloaded(kpId: Int, season: Int?, episode: Int?) -> Bool {
        let itemId = makeItemId(kpId: kpId, season: season, episode: episode)
        return downloads.first(where: { $0.id == itemId })?.status == .completed
    }

    func getDownloadItem(kpId: Int, season: Int?, episode: Int?) -> DownloadItem? {
        let itemId = makeItemId(kpId: kpId, season: season, episode: episode)
        return downloads.first(where: { $0.id == itemId })
    }

    func startDownload(
        details: MediaDetailsDto,
        season: Int?,
        episode: Int?,
        translation: AllohaTranslation,
        preferredQuality: VideoQualityPreference,
        directStreamUrl: String? = nil,
        customHeaders: [String: String]? = nil,
        availableVoices: [String] = []
    ) {
        let kpId: Int = {
            if let kp = details.ids?.kp, kp > 0 { return kp }
            if let kp = details.externalIds?.kp, kp > 0 { return kp }
            if let tmdb = details.ids?.tmdb, tmdb > 0 { return tmdb }
            if let tmdb = details.externalIds?.tmdb, tmdb > 0 { return tmdb }
            if let rawId = details.id, let parsed = Int(rawId), parsed > 0 { return parsed }
            return 0
        }()
        guard kpId > 0 else {
            ToastManager.shared.show(
                title: "Ошибка",
                subtitle: "Не удалось определить ID медиа",
                icon: "exclamationmark.triangle.fill"
            )
            return
        }

        let itemId = makeItemId(kpId: kpId, season: season, episode: episode)

        let localDir: String
        let epTitle: String?
        if let s = season, let e = episode {
            localDir = "downloads/shows/\(kpId)/s\(s)_e\(e)"
            epTitle = "Сезон \(s), Серия \(e)"
        } else {
            localDir = "downloads/movies/\(kpId)"
            epTitle = nil
        }

        var iframeUrl = translation.iframeUrl
        if let s = season, let e = episode, !iframeUrl.isEmpty {
            iframeUrl = injectSeasonEpisode(season: s, episode: e, into: iframeUrl)
        }

        // Cancel any in-flight tasks for this item before starting fresh
        cancelTasks(for: itemId)
        resetTransientState(for: itemId)

        // Clean stale media files from previous download attempts while keeping poster.jpg
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let taskDir = docs.appendingPathComponent(localDir)
            clearDownloadedMediaFiles(in: taskDir)
        }

        var item: DownloadItem
        if let existingIdx = downloads.firstIndex(where: { $0.id == itemId }) {
            downloads[existingIdx].localPlayableFileName = "local.m3u8"
            downloads[existingIdx].status = .pending
            downloads[existingIdx].progress = 0.0
            downloads[existingIdx].downloadedBytes = 0
            downloads[existingIdx].totalBytes = 0
            downloads[existingIdx].errorMessage = nil
            downloads[existingIdx].iframeUrl = iframeUrl
            downloads[existingIdx].directStreamUrl = directStreamUrl
            downloads[existingIdx].customHeaders = customHeaders
            downloads[existingIdx].availableVoices = availableVoices.isEmpty ? nil : availableVoices
            downloads[existingIdx].preferredQuality = preferredQuality
            item = downloads[existingIdx]
        } else {
            item = DownloadItem(
                id: itemId,
                kpId: kpId,
                title: details.title ?? details.originalTitle ?? "Без названия",
                season: season,
                episode: episode,
                episodeTitle: epTitle,
                mediaType: details.type ?? "movie",
                posterUrl: details.poster ?? details.backdrop,
                localDirectory: localDir,
                localPlayableFileName: "local.m3u8",
                progress: 0.0,
                status: .pending,
                downloadedBytes: 0,
                totalBytes: 0,
                translationName: translation.name,
                iframeUrl: iframeUrl,
                preferredQuality: preferredQuality,
                directStreamUrl: directStreamUrl,
                customHeaders: customHeaders,
                availableVoices: availableVoices.isEmpty ? nil : availableVoices,
                addedAt: Date()
            )
            downloads.append(item)
        }

        ToastManager.shared.show(
            title: "Загрузка началась",
            subtitle: "Скачивание «\(item.title)» добавлено в очередь",
            icon: "arrow.down.circle.fill"
        )

        saveDownloads()

        Task {
            await prepareAndEnqueue(itemId: itemId, item: item, preferredQuality: preferredQuality)
        }
    }

    func resumeDownload(id: String) {
        guard let item = downloads.first(where: { $0.id == id }) else { return }
        guard !preparingItemIds.contains(id) else { return }
        reResolveAttemptsByItem[id] = 0
        recoveringSegmentsByItem.removeValue(forKey: id)
        synthesizedSegmentsByItem[id] = 0
        updateItem(id: id) { $0.status = .pending; $0.errorMessage = nil }

        ToastManager.shared.show(
            title: "Загрузка возобновлена",
            subtitle: "Скачивание «\(item.title)» продолжено",
            icon: "play.circle.fill"
        )

        Task {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            let taskDir = docs.appendingPathComponent(item.localDirectory)
            let manifestUrl = taskDir.appendingPathComponent("manifest.json")

            if FileManager.default.fileExists(atPath: manifestUrl.path),
               let data = try? Data(contentsOf: manifestUrl),
               let manifest = try? JSONDecoder().decode(DownloadManifest.self, from: data),
               !manifest.entries.isEmpty {
                self.activeManifests[id] = manifest
                await self.enqueueNextBatch(for: id)
                return
            }
            await prepareAndEnqueue(itemId: id, item: item, preferredQuality: item.preferredQuality)
        }
    }

    func pauseDownload(id: String, silent: Bool = false) {
        updateItem(id: id) {
            $0.status = .paused
            $0.errorMessage = "Приостановлено"
        }

        if !silent {
            ToastManager.shared.show(
                title: "Пауза",
                icon: "pause.circle.fill"
            )
        }

        recoveringSegmentsByItem.removeValue(forKey: id)
        activeEdgeSessions.removeValue(forKey: id)?.stop()
        cancelTasks(for: id)
    }

    func deleteDownload(id: String) {
        pauseDownload(id: id, silent: true)

        if let idx = downloads.firstIndex(where: { $0.id == id }) {
            let item = downloads[idx]

            ToastManager.shared.show(
                title: "Удалено",
                subtitle: item.title,
                icon: "trash.fill"
            )

            downloads.remove(at: idx)
            saveDownloads()

            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            let taskDir = docs.appendingPathComponent(item.localDirectory)
            try? FileManager.default.removeItem(at: taskDir)
        }
        resetTransientState(for: id)
        preparingItemIds.remove(id)
        assemblingItemIds.remove(id)
    }

    private func resetTransientState(for itemId: String) {
        activeManifests.removeValue(forKey: itemId)
        downloadedSegmentsCache.removeValue(forKey: itemId)
        recoveringSegmentsByItem.removeValue(forKey: itemId)
        preferredHostByItem.removeValue(forKey: itemId)
        reResolveAttemptsByItem.removeValue(forKey: itemId)
        synthesizedSegmentsByItem.removeValue(forKey: itemId)
        activeEdgeSessions.removeValue(forKey: itemId)?.stop()
    }

    private func clearDownloadedMediaFiles(in taskDir: URL) {
        let fm = FileManager.default
        if let oldFiles = try? fm.contentsOfDirectory(atPath: taskDir.path) {
            for f in oldFiles where f != "poster.jpg" {
                try? fm.removeItem(at: taskDir.appendingPathComponent(f))
            }
        }
    }

    private func cancelTasks(for itemId: String) {
        session.getAllTasks { tasks in
            for task in tasks {
                if let desc = task.taskDescription, desc.hasPrefix("\(itemId)|") {
                    task.cancel()
                }
            }
        }
    }

    private func makeItemId(kpId: Int, season: Int?, episode: Int?) -> String {
        if let s = season, let e = episode {
            return "kp_\(kpId)_s\(s)_e\(e)"
        }
        return "kp_\(kpId)"
    }

    private func updateItem(id: String, block: @escaping (inout DownloadItem) -> Void) {
        if let idx = downloads.firstIndex(where: { $0.id == id }) {
            block(&downloads[idx])
            saveDownloads()
        }
    }

    private func targetHeight(for quality: VideoQualityPreference) -> Int {
        switch quality {
        case .q1080: return 1080
        case .q720: return 720
        case .q480: return 480
        case .q360: return 360
        default: return 1080
        }
    }

    private func pickAllohaQualityUrl(
        from qualityVariants: [[String: Any]],
        preferredQuality: VideoQualityPreference
    ) -> (primary: String, mirrors: [String])? {
        let target = targetHeight(for: preferredQuality)
        struct Candidate {
            let url: String
            let mirrors: [String]
            let height: Int
        }
        var candidates: [Candidate] = []
        for variant in qualityVariants {
            guard let url = (variant["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !url.isEmpty else { continue }
            let lower = url.lowercased()
            if lower.contains("av01") || lower.contains("_av1") || lower.contains(".av1") { continue }
            let label = (variant["label"] as? String) ?? ""
            let h = AllohaRuntimeParser.qualityHeight(label)
            let mirrors = (variant["fallbackUrls"] as? [String]) ?? []
            candidates.append(Candidate(url: url, mirrors: mirrors, height: h))
        }
        guard !candidates.isEmpty else { return nil }
        let capped = candidates.filter { $0.height == 0 || $0.height <= 1080 }
        let pool = capped.isEmpty ? candidates : capped

        let eligible = pool.filter { $0.height > 0 && $0.height <= target }
        if let best = eligible.sorted(by: { $0.height > $1.height }).first {
            return (best.url, best.mirrors)
        }
        let closest = pool.sorted { a, b in
            if a.height > 0 && b.height > 0 {
                return abs(a.height - target) < abs(b.height - target)
            }
            return a.height > b.height
        }.first!
        return (closest.url, closest.mirrors)
    }

    private func prepareAndEnqueue(
        itemId: String,
        item: DownloadItem,
        preferredQuality: VideoQualityPreference,
        forceRefresh: Bool = false
    ) async {
        guard !preparingItemIds.contains(itemId) else {
            AppDiagnostics.shared.log("[DownloadManager] Coalesced duplicate prepareAndEnqueue")
            return
        }
        preparingItemIds.insert(itemId)
        defer { preparingItemIds.remove(itemId) }

        cancelTasks(for: itemId)
        recoveringSegmentsByItem.removeValue(forKey: itemId)

        updateItem(id: itemId) {
            $0.status = .downloading
            $0.errorMessage = nil
        }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let taskDir = docs.appendingPathComponent(item.localDirectory)
        try? FileManager.default.createDirectory(at: taskDir, withIntermediateDirectories: true)

        let manifestUrl = taskDir.appendingPathComponent("manifest.json")
        let previousManifest: DownloadManifest? = activeManifests[itemId] ?? {
            guard let data = try? Data(contentsOf: manifestUrl) else { return nil }
            return try? JSONDecoder().decode(DownloadManifest.self, from: data)
        }()

        if let posterStr = item.posterUrl, let posterUrl = URL(string: posterStr) {
            let posterFile = taskDir.appendingPathComponent("poster.jpg")
            if !FileManager.default.fileExists(atPath: posterFile.path) {
                if let posterData = try? await downloadDataDirectly(from: posterUrl, headers: [:]) {
                    try? posterData.write(to: posterFile)
                }
            }
        }

        var streamUrlString: String = ""
        var mirrorUrls: [String] = []
        var headers: [String: String] = [:]
        var availableVoices: [String] = item.availableVoices ?? []
        var resolvedSourceOrigin: String = "primary"

        let preferFreshBackupOnly = forceRefresh && (previousManifest?.sourceOrigin == "backup" || item.iframeUrl.isEmpty)

        // 1. Prioritize directStreamUrl when starting fresh on an explicit direct/backup URL
        if !forceRefresh, let direct = item.directStreamUrl, !direct.isEmpty {
            streamUrlString = direct
            headers = item.customHeaders ?? CollapsRepository.streamHeaders
            resolvedSourceOrigin = "backup"
        } else if !preferFreshBackupOnly, !item.iframeUrl.isEmpty {
            // 2. Primary Source via runtime resolver (invalidate cache on forced refresh)
            if forceRefresh {
                AllohaRuntimeResolver.invalidateCache(for: item.iframeUrl)
            }
            let resolver = AllohaRuntimeResolver()
            var resolved: [String: Any]? = nil
            do {
                resolved = try await resolver.resolve(iframeUrl: item.iframeUrl)
            } catch {
                AppDiagnostics.shared.log("[DownloadManager] Primary resolver error: \(DiagnosticLogPrivacy.errorSummary(error))")
            }

            if let resolved {
                var resolvedStreamUrl = (resolved["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let audioVariants = (resolved["audioVariants"] as? [[String: Any]]) ?? []
                let matchingVariant = audioVariants.first(where: { variant in
                    let title = (variant["title"] as? String) ?? ""
                    return allohaTranslationNamesMatch(title, item.translationName)
                })
                let qualityList = (matchingVariant?["qualityVariants"] as? [[String: Any]])
                    ?? (resolved["qualityVariants"] as? [[String: Any]])
                    ?? []

                if let picked = pickAllohaQualityUrl(from: qualityList, preferredQuality: preferredQuality) {
                    resolvedStreamUrl = picked.primary
                    mirrorUrls = picked.mirrors
                } else if let matchingVariant,
                          let variantUrl = (matchingVariant["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !variantUrl.isEmpty {
                    resolvedStreamUrl = variantUrl
                }

                streamUrlString = resolvedStreamUrl
                resolvedSourceOrigin = "primary"
                var h = (resolved["headers"] as? [String: String]) ?? [:]
                if h["Referer"] == nil && h["referer"] == nil {
                    h["Referer"] = "https://api.alloha.tv/"
                }
                if h["Origin"] == nil && h["origin"] == nil {
                    h["Origin"] = "https://api.alloha.tv"
                }
                if h["User-Agent"] == nil && h["user-agent"] == nil {
                    h["User-Agent"] = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Safari/537.36"
                }
                headers = h
                if let edgeSessionDict = resolved["edgeSession"] as? [String: Any] {
                    let trackId = (matchingVariant?["audioId"] as? String)
                        ?? (audioVariants.first?["audioId"] as? String)
                        ?? ""
                    if let edgeConfig = AllohaEdgeSessionConfig(
                        dictionary: edgeSessionDict,
                        headers: h,
                        resolution: preferredQuality.rawValue,
                        trackId: trackId
                    ) {
                        activeEdgeSessions.removeValue(forKey: itemId)?.stop()
                        let manager = AllohaEdgeSessionManager()
                        activeEdgeSessions[itemId] = manager
                        manager.start(config: edgeConfig, initialTime: 0) { [weak self] edgeHash, playlistHash in
                            Task { @MainActor [weak self] in
                                guard let self, var manifest = self.activeManifests[itemId] else { return }
                                manifest.headers[AllohaStreamHeaderPolicy.segmentControlKey] = edgeHash
                                manifest.headers["accepts-controls"] = edgeHash
                                if let playlistHash, !playlistHash.isEmpty {
                                    manifest.headers[AllohaStreamHeaderPolicy.playlistControlKey] = playlistHash
                                }
                                self.activeManifests[itemId] = manifest
                            }
                        }
                    }
                }
            }
        }

        // Bail out if user paused or deleted this download while resolving
        guard let currentItem = downloads.first(where: { $0.id == itemId }),
              currentItem.status == .downloading || currentItem.status == .pending else {
            return
        }

        // 3. Multi-source fallback (or fresh backup refresh): fetch fresh Backup stream
        if streamUrlString.isEmpty {
            AppDiagnostics.shared.log("[DownloadManager] Fetching backup stream (forceRefresh=\(forceRefresh))...")
            let isTv = item.season != nil
            if let collaps = try? await CollapsRepository.shared.fetchMedia(
                kpId: item.kpId > 0 ? item.kpId : nil,
                title: item.title,
                isTv: isTv
            ) {
                let res = collaps.apiResult
                var fallbackUrl: String? = nil
                var fallbackVoices: [String] = []
                if let s = item.season, let e = item.episode {
                    if let sObj = res.seasons.first(where: { $0.season == s }),
                       let epObj = sObj.episodes.first(where: { $0.episode == e }) {
                        fallbackVoices = epObj.translations.map(\.name)
                        fallbackUrl = epObj.translations.first(where: { allohaTranslationNamesMatch($0.name, item.translationName) })?.streamUrl
                            ?? epObj.translations.first?.streamUrl
                    }
                } else if let movie = res.movie {
                    fallbackVoices = movie.translations.map(\.name)
                    fallbackUrl = movie.translations.first(where: { allohaTranslationNamesMatch($0.name, item.translationName) })?.streamUrl
                        ?? movie.translations.first?.streamUrl
                }
                if let fallbackUrl, !fallbackUrl.isEmpty {
                    streamUrlString = fallbackUrl
                    headers = CollapsRepository.streamHeaders
                    resolvedSourceOrigin = "backup"
                    if availableVoices.isEmpty {
                        availableVoices = fallbackVoices
                    }
                    updateItem(id: itemId) {
                        $0.directStreamUrl = fallbackUrl
                        $0.customHeaders = headers
                        $0.availableVoices = availableVoices.isEmpty ? nil : availableVoices
                    }
                }
            }
        }

        guard let liveItem = downloads.first(where: { $0.id == itemId }),
              liveItem.status == .downloading || liveItem.status == .pending else {
            return
        }

        guard !streamUrlString.isEmpty, let initialTargetUrl = URL(string: streamUrlString) else {
            await finishWithError(id: itemId, message: "Не удалось получить источник видео")
            return
        }

        // 4. Handle Direct MP4 Video Stream
        let isDirectMp4 = initialTargetUrl.pathExtension.lowercased() == "mp4" && !streamUrlString.lowercased().contains(".m3u8")
        if isDirectMp4 {
            var request = URLRequest(url: initialTargetUrl)
            for (k, v) in AllohaStreamHeaderPolicy.effectiveHeaders(from: headers, isPlaylist: false) {
                request.setValue(v, forHTTPHeaderField: k)
            }
            if request.value(forHTTPHeaderField: "User-Agent") == nil {
                request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
            }
            let task = session.downloadTask(with: request)
            task.taskDescription = "\(itemId)|direct|0|\(item.localDirectory)|video_incoming.mp4"
            task.resume()
            return
        }

        // 5. Handle HLS Stream (Master + Media playlists, including split video+audio)
        let isInitialCollaps = headers["Referer"]?.lowercased().contains("kinokrad") == true
            || (initialTargetUrl.host?.lowercased().contains("interkh") == true)
        var candidatePlaylistUrls = [initialTargetUrl] + mirrorUrls.compactMap { URL(string: $0) }
        if isInitialCollaps {
            for host in HlsDownloadPlaylistParser.collapsDefaultFailoverHosts {
                if let altUrl = HlsDownloadPlaylistParser.replacingHost(in: initialTargetUrl, with: host),
                   !candidatePlaylistUrls.contains(altUrl) {
                    candidatePlaylistUrls.append(altUrl)
                }
            }
        }

        let playlistHeaders = AllohaStreamHeaderPolicy.effectiveHeaders(from: headers, isPlaylist: true)
        var fetchedPlaylist: (url: URL, content: String)? = nil
        for candidate in candidatePlaylistUrls {
            if let data = try? await downloadDataDirectly(from: candidate, headers: playlistHeaders),
               let text = String(data: data, encoding: .utf8),
               text.contains("#EXTM3U") {
                fetchedPlaylist = (candidate, text)
                break
            }
        }

        guard let fetchedPlaylist else {
            await finishWithError(id: itemId, message: "Не удалось загрузить плейлист видео")
            return
        }

        let isCollaps = isInitialCollaps
            || (fetchedPlaylist.url.host?.lowercased().contains("interkh") == true)

        let failoverHosts = HlsDownloadPlaylistParser.collectFailoverHosts(
            masterContent: fetchedPlaylist.content,
            primaryHost: fetchedPlaylist.url.host,
            mirrorUrls: mirrorUrls,
            isCollaps: isCollaps
        )

        let masterSelection = HlsDownloadPlaylistParser.resolveMasterPlaylist(
            content: fetchedPlaylist.content,
            baseUrl: fetchedPlaylist.url,
            targetHeight: targetHeight(for: preferredQuality),
            preferredVoiceName: item.translationName,
            availableVoices: availableVoices
        )

        let videoPlaylistUrl = masterSelection.videoPlaylistUrl
        let videoPlaylistContent: String
        if videoPlaylistUrl == fetchedPlaylist.url {
            videoPlaylistContent = fetchedPlaylist.content
        } else {
            do {
                let data = try await downloadDataWithFailover(
                    from: videoPlaylistUrl,
                    headers: playlistHeaders,
                    failoverHosts: failoverHosts,
                    isCollaps: isCollaps
                )
                guard let str = String(data: data, encoding: .utf8), str.contains("#EXT") else {
                    throw URLError(.cannotDecodeContentData)
                }
                videoPlaylistContent = str
            } catch {
                await finishWithError(id: itemId, message: "Ошибка загрузки дорожки видео")
                return
            }
        }

        var audioParsed: HlsDownloadPlaylistParser.ParsedMediaPlaylist? = nil
        if let audioUrl = masterSelection.audioPlaylistUrl {
            do {
                let data = try await downloadDataWithFailover(
                    from: audioUrl,
                    headers: playlistHeaders,
                    failoverHosts: failoverHosts,
                    isCollaps: isCollaps
                )
                if let str = String(data: data, encoding: .utf8), str.contains("#EXT") {
                    let parsed = HlsDownloadPlaylistParser.parseMediaPlaylist(
                        content: str,
                        baseUrl: audioUrl,
                        trackKind: "audio",
                        filePrefix: "a_",
                        isCollaps: isCollaps
                    )
                    if !parsed.segments.isEmpty {
                        audioParsed = parsed
                    }
                }
            } catch {
                AppDiagnostics.shared.log("[DownloadManager] Audio playlist fetch failed: \(DiagnosticLogPrivacy.errorSummary(error))")
                await finishWithError(id: itemId, message: "Не удалось загрузить аудиодорожку")
                return
            }
        }

        let isSplitAudio = audioParsed != nil
        let videoParsed = HlsDownloadPlaylistParser.parseMediaPlaylist(
            content: videoPlaylistContent,
            baseUrl: videoPlaylistUrl,
            trackKind: isSplitAudio ? "video" : "muxed",
            filePrefix: "v_",
            isCollaps: isCollaps
        )

        guard !videoParsed.segments.isEmpty else {
            await finishWithError(id: itemId, message: "Плейлист не содержит фрагментов")
            return
        }

        let allResourcesKeys = videoParsed.keys + (audioParsed?.keys ?? [])
        let allResourcesInits = videoParsed.initMaps + (audioParsed?.initMaps ?? [])
        let combinedEntries = videoParsed.segments + (audioParsed?.segments ?? [])

        let manifest = DownloadManifest(
            itemId: itemId,
            segmentUrls: combinedEntries.map(\.url),
            headers: headers,
            keyUrl: allResourcesKeys.first?.url,
            localDirectory: item.localDirectory,
            entries: combinedEntries,
            isSplitAudio: isSplitAudio,
            isFmp4: videoParsed.isFmp4,
            totalDuration: videoParsed.totalDuration,
            sourceOrigin: resolvedSourceOrigin,
            failoverHosts: failoverHosts,
            isCollaps: isCollaps
        )

        // Source-switch hygiene: if source switched (e.g. Primary -> Backup) or stream layout changed,
        // wipe stale incompatible segments BEFORE writing new keys/inits/playlists so streams are NEVER mixed.
        if let prev = previousManifest, !manifest.isCompatible(with: prev) {
            AppDiagnostics.shared.log("[DownloadManager] Stream changed (\(prev.sourceOrigin)/\(prev.entries.count) -> \(manifest.sourceOrigin)/\(manifest.entries.count)); wiping incompatible segments")
            clearDownloadedMediaFiles(in: taskDir)
            downloadedSegmentsCache.removeValue(forKey: itemId)
            preferredHostByItem.removeValue(forKey: itemId)
            synthesizedSegmentsByItem.removeValue(forKey: itemId)
        } else if previousManifest == nil {
            downloadedSegmentsCache.removeValue(forKey: itemId)
        }

        let segmentHeaders = AllohaStreamHeaderPolicy.effectiveHeaders(from: headers, isPlaylist: false)

        // Download all required decryption keys (with failover hosts; fail cleanly if missing)
        for keyRes in allResourcesKeys {
            do {
                let keyData = try await downloadResourceWithRetry(
                    keyRes,
                    headers: segmentHeaders,
                    failoverHosts: failoverHosts,
                    isCollaps: isCollaps
                )
                guard keyData.count == 16 else {
                    throw NSError(domain: "ru.sloosh.download", code: 422, userInfo: [NSLocalizedDescriptionKey: "Некорректный ключ шифрования (\(keyData.count) Б)"])
                }
                try writeExcludedFile(data: keyData, to: taskDir.appendingPathComponent(keyRes.fileName))
            } catch {
                AppDiagnostics.shared.log("[DownloadManager] Failed to fetch key: \(DiagnosticLogPrivacy.errorSummary(error))")
                await finishWithError(id: itemId, message: "Не удалось загрузить ключ видео")
                return
            }
        }

        // Download all required fMP4 init segments (with failover hosts; fail cleanly if missing)
        for initRes in allResourcesInits {
            do {
                let initData = try await downloadResourceWithRetry(
                    initRes,
                    headers: segmentHeaders,
                    failoverHosts: failoverHosts,
                    isCollaps: isCollaps
                )
                guard !initData.isEmpty else {
                    throw NSError(domain: "ru.sloosh.download", code: 422, userInfo: [NSLocalizedDescriptionKey: "Пустой init-сегмент"])
                }
                try writeExcludedFile(data: initData, to: taskDir.appendingPathComponent(initRes.fileName))
            } catch {
                AppDiagnostics.shared.log("[DownloadManager] Failed to fetch init map: \(DiagnosticLogPrivacy.errorSummary(error))")
                await finishWithError(id: itemId, message: "Не удалось загрузить заголовок видео")
                return
            }
        }

        // Write clean local HLS playlists (used as fallback if remux cannot run)
        do {
            if let audioParsed {
                try videoParsed.rewrittenPlaylist.write(to: taskDir.appendingPathComponent("video.m3u8"), atomically: true, encoding: .utf8)
                try audioParsed.rewrittenPlaylist.write(to: taskDir.appendingPathComponent("audio.m3u8"), atomically: true, encoding: .utf8)
                let localMaster = HlsDownloadPlaylistParser.buildLocalMasterPlaylist(
                    videoPlaylistName: "video.m3u8",
                    audioPlaylistName: "audio.m3u8",
                    audioName: masterSelection.audioDisplayName ?? item.translationName,
                    bandwidth: masterSelection.selectedBandwidth
                )
                try localMaster.write(to: taskDir.appendingPathComponent("local.m3u8"), atomically: true, encoding: .utf8)
            } else {
                try videoParsed.rewrittenPlaylist.write(to: taskDir.appendingPathComponent("local.m3u8"), atomically: true, encoding: .utf8)
            }
            try JSONEncoder().encode(manifest).write(to: manifestUrl, options: .atomic)
        } catch {
            await finishWithError(id: itemId, message: "Не удалось сохранить офлайн-плейлист")
            return
        }

        let hasCachedSegments = downloadedSegmentsCache[itemId] != nil
        updateItem(id: itemId) {
            $0.localPlayableFileName = "local.m3u8"
            $0.totalBytes = Int64(combinedEntries.count)
            if !hasCachedSegments {
                $0.downloadedBytes = 0
            }
        }

        activeManifests[itemId] = manifest

        AppDiagnostics.shared.log("[DownloadManager] Enqueued: source=\(resolvedSourceOrigin), videoSegs=\(videoParsed.segments.count), audioSegs=\(audioParsed?.segments.count ?? 0), fMP4=\(videoParsed.isFmp4), keys=\(allResourcesKeys.count), inits=\(allResourcesInits.count), failoverHosts=\(failoverHosts.count)")
        await enqueueNextBatch(for: itemId)
    }

    private func writeExcludedFile(data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        var mutable = url
        try? mutable.setResourceValues(rv)
    }

    private func downloadDataWithFailover(
        from url: URL,
        headers: [String: String],
        failoverHosts: [String],
        isCollaps: Bool
    ) async throws -> Data {
        do {
            return try await downloadDataDirectly(from: url, headers: headers)
        } catch let primaryError {
            let plan = HlsDownloadPlaylistParser.buildSegmentRecoveryPlan(
                originalUrl: url,
                failedHost: url.host,
                failoverHosts: failoverHosts,
                isCollaps: isCollaps
            )
            for attempt in plan.prefix(4) {
                if attempt.delayMs > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt.delayMs) * 1_000_000)
                }
                var reqHeaders = headers
                if attempt.stripRefererOrigin {
                    reqHeaders.removeValue(forKey: "Referer")
                    reqHeaders.removeValue(forKey: "referer")
                    reqHeaders.removeValue(forKey: "Origin")
                    reqHeaders.removeValue(forKey: "origin")
                }
                if let data = try? await downloadDataDirectly(from: attempt.url, headers: reqHeaders, useRecoverySession: true),
                   !data.isEmpty {
                    return data
                }
            }
            throw primaryError
        }
    }

    private func downloadResourceWithRetry(
        _ res: HlsDownloadPlaylistParser.ResourceDownload,
        headers: [String: String],
        failoverHosts: [String],
        isCollaps: Bool
    ) async throws -> Data {
        var reqHeaders = headers
        if let start = res.byteRangeStart, let len = res.byteRangeLength, len > 0 {
            reqHeaders["Range"] = "bytes=\(start)-\(start + len - 1)"
        }
        return try await downloadDataWithFailover(
            from: res.url,
            headers: reqHeaders,
            failoverHosts: failoverHosts,
            isCollaps: isCollaps
        )
    }

    private func enqueueNextBatch(for itemId: String) async {
        guard !preparingItemIds.contains(itemId) else { return }
        guard let item = downloads.first(where: { $0.id == itemId }), item.status == .downloading || item.status == .pending else { return }
        if activeManifests[itemId] == nil {
            if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let manifestUrl = docs.appendingPathComponent(item.localDirectory).appendingPathComponent("manifest.json")
                if let data = try? Data(contentsOf: manifestUrl),
                   let restored = try? JSONDecoder().decode(DownloadManifest.self, from: data) {
                    activeManifests[itemId] = restored
                }
            }
        }
        guard let manifest = activeManifests[itemId] else { return }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let taskDir = docs.appendingPathComponent(manifest.localDirectory)
        let entries = manifest.entries
        let totalSegments = entries.count

        let downloadedSet: Set<Int>
        if let cached = downloadedSegmentsCache[itemId] {
            downloadedSet = cached
        } else {
            let fileNames = entries.map(\.fileName)
            let initialSet = await Task.detached(priority: .background) { () -> Set<Int> in
                var set = Set<Int>()
                let fm = FileManager.default
                for i in 0..<fileNames.count {
                    let fileUrl = taskDir.appendingPathComponent(fileNames[i])
                    if let size = (try? fm.attributesOfItem(atPath: fileUrl.path)[.size] as? Int64), size > 0 {
                        set.insert(i)
                    }
                }
                return set
            }.value
            downloadedSegmentsCache[itemId] = initialSet
            downloadedSet = initialSet
        }

        let downloadedCount = downloadedSet.count
        let missingIndices = (0..<totalSegments).filter { !downloadedSet.contains($0) }

        let progress = totalSegments > 0 ? (Double(downloadedCount) / Double(totalSegments)) : 0.0
        updateItem(id: itemId) {
            $0.progress = progress
            $0.downloadedBytes = Int64(downloadedCount)
            $0.totalBytes = Int64(totalSegments)
            $0.status = .downloading
        }

        if downloadedCount == totalSegments && totalSegments > 0 {
            resetTransientState(for: itemId)
            await finalizeAndAssembleMP4(for: itemId)
            return
        }

        let activeBgTasks = await session.tasks.2
        let runningForThisItem = Set(activeBgTasks.compactMap { task -> Int? in
            guard let desc = task.taskDescription, desc.starts(with: "\(itemId)|") else { return nil }
            let comps = desc.split(separator: "|")
            if comps.count >= 2, let idx = Int(comps[1]) { return idx }
            return nil
        })
        let recoveringForThisItem = recoveringSegmentsByItem[itemId] ?? []
        let inFlightCount = runningForThisItem.union(recoveringForThisItem).count

        let neededSlots = max(0, concurrencyLimit - inFlightCount)
        if neededSlots > 0 {
            let preferredHost = preferredHostByItem[itemId]
            let indicesToStart = missingIndices
                .filter { !runningForThisItem.contains($0) && !recoveringForThisItem.contains($0) }
                .prefix(neededSlots)
            for idx in indicesToStart {
                let entry = entries[idx]
                let effectiveUrl: URL = {
                    if let preferredHost,
                       !preferredHost.isEmpty,
                       let rewritten = HlsDownloadPlaylistParser.replacingHost(in: entry.url, with: preferredHost) {
                        return rewritten
                    }
                    return entry.url
                }()
                var request = URLRequest(url: effectiveUrl)
                let segHeaders = AllohaStreamHeaderPolicy.effectiveHeaders(from: manifest.headers, isPlaylist: false)
                for (k, v) in segHeaders { request.setValue(v, forHTTPHeaderField: k) }
                if let start = entry.byteRangeStart, let len = entry.byteRangeLength, len > 0 {
                    request.setValue("bytes=\(start)-\(start + len - 1)", forHTTPHeaderField: "Range")
                }
                if request.value(forHTTPHeaderField: "User-Agent") == nil {
                    request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
                }

                let task = session.downloadTask(with: request)
                task.taskDescription = "\(itemId)|\(idx)|0|\(manifest.localDirectory)|\(entry.fileName)"
                task.resume()
            }
        }
    }

    // MARK: - URLSessionDownloadDelegate

    private struct TaskInfo {
        let itemId: String
        let isDirect: Bool
        let index: Int
        let retries: Int
        let localDirectory: String
        let fileName: String
    }

    private nonisolated func extractTaskInfo(desc: String) -> TaskInfo? {
        let parts = desc.split(separator: "|")
        guard parts.count >= 4 else { return nil }
        let itemId = String(parts[0])
        let isDirect = parts[1] == "direct"
        let idx = isDirect ? 0 : (Int(parts[1]) ?? 0)
        let retries = Int(parts[2]) ?? 0
        let localDirectory = String(parts[3])
        let fileName: String
        if parts.count >= 5 {
            fileName = String(parts[4])
        } else {
            fileName = isDirect ? "video_incoming.mp4" : "segment_\(idx).ts"
        }
        return TaskInfo(
            itemId: itemId,
            isDirect: isDirect,
            index: idx,
            retries: retries,
            localDirectory: localDirectory,
            fileName: fileName
        )
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // Foundation follows background-session redirects automatically. This
        // handler is defensive if called, not a guarantee of download isolation.
        completionHandler(MediaRedirectPolicy.redirectedRequest(
            request,
            responseURL: response.url,
            currentRequest: task.currentRequest,
            originalRequest: task.originalRequest
        ))
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let desc = downloadTask.taskDescription, let comps = extractTaskInfo(desc: desc) else { return }

        let taskUrl = downloadTask.currentRequest?.url ?? downloadTask.originalRequest?.url
        let failedHost = taskUrl?.host

        if let httpResponse = downloadTask.response as? HTTPURLResponse {
            guard (200...299).contains(httpResponse.statusCode) else {
                AppDiagnostics.shared.log("[DownloadManager] HTTP \(httpResponse.statusCode) on \(comps.isDirect ? "direct" : "seg \(comps.index)") (upstream)")
                Task { @MainActor in
                    await self.handleSegmentFailure(comps: comps, statusCode: httpResponse.statusCode, failedHost: failedHost)
                }
                return
            }
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int64) ?? 0
        guard fileSize > 0 else {
            AppDiagnostics.shared.log("[DownloadManager] Zero-byte download on \(comps.isDirect ? "direct" : "seg \(comps.index)") (upstream)")
            Task { @MainActor in
                await self.handleSegmentFailure(comps: comps, statusCode: 0, failedHost: failedHost)
            }
            return
        }

        // Fast-path guard against Collaps in-place 268,088-byte 60fps promo banner swaps in TS video segments
        if !comps.isDirect,
           fileSize == HlsSegmentShield.knownBannerByteLength,
           comps.fileName.hasPrefix("v_seg_"),
           comps.fileName.hasSuffix(".ts"),
           let data = try? Data(contentsOf: location) {
            let eTag = (downloadTask.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
            if case .suspectAdSwap(let reason) = HlsSegmentShield.evaluateSegment(
                prefixData: data,
                isComplete: true,
                expectedContentLength: fileSize,
                eTag: eTag,
                baselineSps: nil,
                declaredMaxFps: nil
            ) {
                AppDiagnostics.shared.log("[DownloadManager] Rejected swapped banner on seg \(comps.index) (\(reason)); routing to failover")
                Task { @MainActor in
                    await self.handleSegmentFailure(comps: comps, statusCode: 409, failedHost: failedHost)
                }
                return
            }
        }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let taskDir = docs.appendingPathComponent(comps.localDirectory)
        try? FileManager.default.createDirectory(at: taskDir, withIntermediateDirectories: true)

        if comps.isDirect {
            let incomingUrl = taskDir.appendingPathComponent("video_incoming.mp4")
            try? FileManager.default.removeItem(at: incomingUrl)
            do {
                try FileManager.default.moveItem(at: location, to: incomingUrl)
            } catch {
                Task { @MainActor in
                    await self.finishWithError(id: comps.itemId, message: "Не удалось сохранить загруженный файл")
                }
                return
            }

            Task { @MainActor in
                await self.finalizeDirectDownload(itemId: comps.itemId, taskDir: taskDir, incomingUrl: incomingUrl)
            }
            return
        }

        let finalUrl = taskDir.appendingPathComponent(comps.fileName)
        do {
            try OfflineHLSPackage.commitSegment(from: location, to: finalUrl, expectedSize: fileSize)
        } catch {
            Task { @MainActor in
                guard let item = self.downloads.first(where: { $0.id == comps.itemId }),
                      item.status == .downloading || item.status == .pending else { return }
                self.downloadedSegmentsCache.removeValue(forKey: comps.itemId)
                await self.finishWithError(id: comps.itemId, message: "Не удалось сохранить фрагмент на устройстве")
            }
            return
        }

        Task { @MainActor in
            var bgTaskId: UIBackgroundTaskIdentifier = .invalid
            bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "ProcessSegment_\(comps.itemId)_\(comps.index)") {
                if bgTaskId != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskId)
                    bgTaskId = .invalid
                }
            }
            defer {
                if bgTaskId != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskId)
                    bgTaskId = .invalid
                }
            }
            guard !self.preparingItemIds.contains(comps.itemId),
                  let item = self.downloads.first(where: { $0.id == comps.itemId }),
                  item.status == .downloading || item.status == .pending else {
                return
            }
            if self.downloadedSegmentsCache[comps.itemId] != nil {
                self.downloadedSegmentsCache[comps.itemId]?.insert(comps.index)
            }
            await self.enqueueNextBatch(for: comps.itemId)
        }
    }

    private func finalizeDirectDownload(itemId: String, taskDir: URL, incomingUrl: URL) async {
        assemblingItemIds.insert(itemId)
        defer { assemblingItemIds.remove(itemId) }

        let finalMp4 = taskDir.appendingPathComponent("video.mp4")
        let result: Result<Int64, Error> = await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let container = OfflineMediaRemuxer.inspectContainer(at: incomingUrl)

            do {
                switch container {
                case .standardMp4:
                    guard await OfflineMediaRemuxer.isPlayableStandardMp4(at: incomingUrl) else {
                        throw OfflineMediaRemuxer.RemuxError.validationFailed("direct mp4 unplayable")
                    }
                    try? fm.removeItem(at: finalMp4)
                    try fm.moveItem(at: incomingUrl, to: finalMp4)
                case .fragmentedMp4(hasMoov: true):
                    let tempOut = taskDir.appendingPathComponent("video_assembling.mp4")
                    try await OfflineMediaRemuxer.remuxSingleFmp4File(inputUrl: incomingUrl, outputUrl: tempOut)
                    guard await OfflineMediaRemuxer.isPlayableStandardMp4(at: tempOut) else {
                        try? fm.removeItem(at: tempOut)
                        throw OfflineMediaRemuxer.RemuxError.validationFailed("remuxed direct fMP4 unplayable")
                    }
                    try? fm.removeItem(at: finalMp4)
                    try fm.moveItem(at: tempOut, to: finalMp4)
                    try? fm.removeItem(at: incomingUrl)
                case .mpegTS:
                    let tempOut = taskDir.appendingPathComponent("video_assembling.mp4")
                    let seg = OfflineMediaRemuxer.SegmentInput(url: incomingUrl, mediaSequence: 0, keyData: nil, ivData: nil, isDiscontinuity: false)
                    try await OfflineMediaRemuxer.remuxMpegTS(videoSegments: [seg], outputUrl: tempOut)
                    guard await OfflineMediaRemuxer.isPlayableStandardMp4(at: tempOut) else {
                        try? fm.removeItem(at: tempOut)
                        throw OfflineMediaRemuxer.RemuxError.validationFailed("remuxed direct TS unplayable")
                    }
                    try? fm.removeItem(at: finalMp4)
                    try fm.moveItem(at: tempOut, to: finalMp4)
                    try? fm.removeItem(at: incomingUrl)
                case .fragmentedMp4(hasMoov: false), .unknown:
                    try? fm.removeItem(at: incomingUrl)
                    throw OfflineMediaRemuxer.RemuxError.invalidInput("unsupported direct file (\(container))")
                }

                let exactSize = ((try? fm.attributesOfItem(atPath: finalMp4.path))?[.size] as? Int64) ?? 0
                guard exactSize > 1000 else {
                    throw OfflineMediaRemuxer.RemuxError.validationFailed("empty output")
                }
                return .success(exactSize)
            } catch {
                try? fm.removeItem(at: incomingUrl)
                return .failure(error)
            }
        }.value

        switch result {
        case .success(let exactSize):
            updateItem(id: itemId) {
                $0.localPlayableFileName = "video.mp4"
                $0.downloadedBytes = exactSize
                $0.totalBytes = exactSize
                $0.progress = 1.0
                $0.status = .completed
            }
            if let item = downloads.first(where: { $0.id == itemId }) {
                ToastManager.shared.show(
                    title: "Загрузка завершена",
                    subtitle: "«\(item.title)» сохранено",
                    icon: "checkmark.circle.fill"
                )
            }
        case .failure(let error):
            AppDiagnostics.shared.log("[DownloadManager] Direct download validation failed: \(DiagnosticLogPrivacy.errorSummary(error))")
            await finishWithError(id: itemId, message: "Загруженный файл повреждён или не поддерживается")
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let desc = task.taskDescription, let comps = extractTaskInfo(desc: desc) else { return }

        if let error = error as NSError?, error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled {
            return
        }

        guard let error else { return }

        let failedHost = (task.currentRequest?.url ?? task.originalRequest?.url)?.host
        let statusCode = (task.response as? HTTPURLResponse)?.statusCode ?? (error as NSError).code

        Task { @MainActor in
            await self.handleSegmentFailure(comps: comps, statusCode: statusCode, failedHost: failedHost)
        }
    }

    private func triggerCoalescedReResolve(itemId: String, reason: String) async -> Bool {
        if preparingItemIds.contains(itemId) {
            return true
        }
        let usedAttempts = reResolveAttemptsByItem[itemId, default: 0]
        guard usedAttempts < maxReResolveAttempts,
              let item = downloads.first(where: { $0.id == itemId }),
              item.status == .downloading || item.status == .pending else {
            return false
        }
        reResolveAttemptsByItem[itemId] = usedAttempts + 1
        AppDiagnostics.shared.log("[DownloadManager] Coalesced stream re-resolve #\(usedAttempts + 1) (\(reason))...")
        await prepareAndEnqueue(itemId: itemId, item: item, preferredQuality: item.preferredQuality, forceRefresh: true)
        return true
    }

    private func handleSegmentFailure(comps: TaskInfo, statusCode: Int, failedHost: String?) async {
        guard let item = downloads.first(where: { $0.id == comps.itemId }),
              item.status == .downloading || item.status == .pending else {
            return
        }
        if preparingItemIds.contains(comps.itemId) {
            return
        }

        if comps.isDirect {
            if await triggerCoalescedReResolve(itemId: comps.itemId, reason: "direct HTTP \(statusCode)") {
                return
            }
            await finishWithError(id: comps.itemId, message: "Ошибка сети при загрузке (код \(statusCode))")
            return
        }

        if downloadedSegmentsCache[comps.itemId]?.contains(comps.index) == true {
            return
        }

        if self.activeManifests[comps.itemId] == nil {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            let manifestUrl = docs.appendingPathComponent(comps.localDirectory).appendingPathComponent("manifest.json")
            if let data = try? Data(contentsOf: manifestUrl),
               let manifest = try? JSONDecoder().decode(DownloadManifest.self, from: data) {
                self.activeManifests[comps.itemId] = manifest
            }
        }

        guard let manifest = self.activeManifests[comps.itemId],
              manifest.entries.indices.contains(comps.index) else {
            await finishWithError(id: comps.itemId, message: "Не удалось восстановить список фрагментов загрузки")
            return
        }

        // Primary CDN token expiration (401/403): immediately coalesce into one clean stream re-resolve
        if (statusCode == 401 || statusCode == 403) && !manifest.isCollaps {
            if await triggerCoalescedReResolve(itemId: comps.itemId, reason: "HTTP \(statusCode) on seg \(comps.index)") {
                return
            }
        }

        if recoveringSegmentsByItem[comps.itemId]?.contains(comps.index) == true {
            return
        }
        recoveringSegmentsByItem[comps.itemId, default: []].insert(comps.index)
        defer {
            recoveringSegmentsByItem[comps.itemId]?.remove(comps.index)
        }

        await recoverFailedSegment(
            itemId: comps.itemId,
            index: comps.index,
            entry: manifest.entries[comps.index],
            manifest: manifest,
            failedHost: failedHost,
            initialStatusCode: statusCode
        )
    }

    private func recoverFailedSegment(
        itemId: String,
        index: Int,
        entry: HlsDownloadPlaylistParser.ParsedSegment,
        manifest: DownloadManifest,
        failedHost: String?,
        initialStatusCode: Int
    ) async {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let taskDir = docs.appendingPathComponent(manifest.localDirectory)
        let finalUrl = taskDir.appendingPathComponent(entry.fileName)

        let plan = HlsDownloadPlaylistParser.buildSegmentRecoveryPlan(
            originalUrl: entry.url,
            failedHost: failedHost ?? preferredHostByItem[itemId] ?? entry.url.host,
            failoverHosts: manifest.failoverHosts,
            isCollaps: manifest.isCollaps
        )

        var lastStatusCode = initialStatusCode
        let failedLower = (failedHost ?? entry.url.host ?? "").lowercased()

        for attempt in plan {
            guard !preparingItemIds.contains(itemId),
                  let liveItem = downloads.first(where: { $0.id == itemId }),
                  liveItem.status == .downloading || liveItem.status == .pending else {
                return
            }

            if attempt.delayMs > 0 {
                try? await Task.sleep(nanoseconds: UInt64(attempt.delayMs) * 1_000_000)
                guard !preparingItemIds.contains(itemId),
                      let postSleepItem = downloads.first(where: { $0.id == itemId }),
                      postSleepItem.status == .downloading || postSleepItem.status == .pending else {
                    return
                }
            }

            var request = URLRequest(url: attempt.url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            let segHeaders = AllohaStreamHeaderPolicy.effectiveHeaders(from: manifest.headers, isPlaylist: false)
            for (k, v) in segHeaders {
                let lower = k.lowercased()
                if attempt.stripRefererOrigin && (lower == "referer" || lower == "origin") {
                    continue
                }
                request.setValue(v, forHTTPHeaderField: k)
            }
            if let start = entry.byteRangeStart, let len = entry.byteRangeLength, len > 0 {
                request.setValue("bytes=\(start)-\(start + len - 1)", forHTTPHeaderField: "Range")
            }
            if request.value(forHTTPHeaderField: "User-Agent") == nil {
                request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
            }

            do {
                let (data, response) = try await recoverySession.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if !(200...299).contains(code) {
                    lastStatusCode = code
                    continue
                }
                guard !data.isEmpty else {
                    lastStatusCode = 0
                    continue
                }

                // Guard against swapped Collaps promo banners during failover too
                if manifest.isCollaps,
                   entry.trackKind != "audio",
                   data.count == Int(HlsSegmentShield.knownBannerByteLength) {
                    let eTag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
                    if case .suspectAdSwap = HlsSegmentShield.evaluateSegment(
                        prefixData: data,
                        isComplete: true,
                        expectedContentLength: Int64(data.count),
                        eTag: eTag,
                        baselineSps: nil,
                        declaredMaxFps: nil
                    ) {
                        lastStatusCode = 409
                        continue
                    }
                }

                try writeExcludedFile(data: data, to: finalUrl)

                let attemptHostLower = attempt.host.lowercased()
                if !attemptHostLower.isEmpty && attemptHostLower != failedLower {
                    if preferredHostByItem[itemId] != attemptHostLower {
                        preferredHostByItem[itemId] = attemptHostLower
                        AppDiagnostics.shared.log("[DownloadManager] Recovered seg \(index) via failover (promoted)")
                    }
                } else {
                    AppDiagnostics.shared.log("[DownloadManager] Recovered seg \(index) via fresh connection")
                }

                if downloadedSegmentsCache[itemId] != nil {
                    downloadedSegmentsCache[itemId]?.insert(index)
                }
                await enqueueNextBatch(for: itemId)
                return
            } catch {
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                    return
                }
                lastStatusCode = nsErr.code
            }
        }

        // All failover attempts exhausted for this segment.
        guard !preparingItemIds.contains(itemId),
              let liveItem = downloads.first(where: { $0.id == itemId }),
              liveItem.status == .downloading || liveItem.status == .pending else {
            return
        }

        // 1. If 401/403 across all hosts, refresh stream tokens once (coalesced)
        if lastStatusCode == 401 || lastStatusCode == 403 {
            if await triggerCoalescedReResolve(itemId: itemId, reason: "seg \(index) HTTP \(lastStatusCode) after failover") {
                return
            }
        }

        // 2. If a Collaps/MPEG-TS audio segment is genuinely missing (404 across every mirror),
        //    synthesize a matching silent ADTS AAC TS chunk (up to 3% / 25 segments max)
        //    so a 1.5 GB movie finishes and remuxes cleanly instead of aborting.
        if entry.trackKind == "audio",
           !manifest.isFmp4,
           (lastStatusCode == 404 || initialStatusCode == 404) {
            let maxAllowed = min(25, max(5, Int(Double(manifest.entries.count) * 0.03)))
            let currentSynthesized = synthesizedSegmentsByItem[itemId, default: 0]
            if currentSynthesized < maxAllowed {
                let silentTs = synthesizeSilentAudioSegment(for: entry, at: index, in: manifest, taskDir: taskDir)
                if (try? writeExcludedFile(data: silentTs, to: finalUrl)) != nil {
                    synthesizedSegmentsByItem[itemId] = currentSynthesized + 1
                    AppDiagnostics.shared.log("[DownloadManager] Missing CDN audio seg \(index) (404 on all mirrors); substituted silent AAC TS (\(silentTs.count)B, count=\(currentSynthesized + 1)/\(maxAllowed))")
                    if downloadedSegmentsCache[itemId] != nil {
                        downloadedSegmentsCache[itemId]?.insert(index)
                    }
                    await enqueueNextBatch(for: itemId)
                    return
                }
            }
        }

        // 3. Final safety net: try one coalesced stream re-resolve before failing (handles rotated CDN paths)
        if reResolveAttemptsByItem[itemId, default: 0] == 0 {
            if await triggerCoalescedReResolve(itemId: itemId, reason: "seg \(index) HTTP \(lastStatusCode) exhausted") {
                return
            }
        }

        await finishWithError(id: itemId, message: "Ошибка сети при загрузке (код \(lastStatusCode))")
    }

    private func synthesizeSilentAudioSegment(
        for entry: HlsDownloadPlaylistParser.ParsedSegment,
        at index: Int,
        in manifest: DownloadManifest,
        taskDir: URL
    ) -> Data {
        var sampleRateIndex = 4 // 44.1 kHz default
        var channelConfig = 2   // Stereo default
        var ptsStart90k: UInt64 = 0

        // Compute cumulative audio elapsed duration before `index`
        var elapsedAudioSec: Double = 0
        var lastExistingAudio: (index: Int, entry: HlsDownloadPlaylistParser.ParsedSegment, elapsedAfter: Double)? = nil
        for i in 0..<manifest.entries.count {
            let candidate = manifest.entries[i]
            guard candidate.trackKind == "audio" else { continue }
            if i == index { break }
            let dur = candidate.duration > 0 ? candidate.duration : 6.0
            elapsedAudioSec += dur
            let path = taskDir.appendingPathComponent(candidate.fileName).path
            if FileManager.default.fileExists(atPath: path) {
                lastExistingAudio = (i, candidate, elapsedAudioSec)
            }
        }
        ptsStart90k = UInt64((elapsedAudioSec * 90_000.0).rounded())

        // Probe the closest already-downloaded audio segment (preferring preceding, falling back to following)
        // to match exact ADTS sample rate, channels & PTS epoch.
        if let prev = lastExistingAudio,
           let prevData = try? Data(contentsOf: taskDir.appendingPathComponent(prev.entry.fileName)),
           case .audioAdts(let info) = HlsSegmentShield.inspectAudioPrefix(prevData, isComplete: true) {
            sampleRateIndex = info.sampleRateIndex
            channelConfig = info.channelConfig
            if let prevPts = info.firstPts90k {
                let prevDur = prev.entry.duration > 0 ? prev.entry.duration : info.decodedDuration
                let gapSec = max(0, elapsedAudioSec - prev.elapsedAfter) + prevDur
                ptsStart90k = prevPts &+ UInt64((gapSec * 90_000.0).rounded())
            }
        } else {
            for i in (index + 1)..<manifest.entries.count {
                let candidate = manifest.entries[i]
                guard candidate.trackKind == "audio" else { continue }
                let path = taskDir.appendingPathComponent(candidate.fileName)
                if let nextData = try? Data(contentsOf: path),
                   case .audioAdts(let info) = HlsSegmentShield.inspectAudioPrefix(nextData, isComplete: true) {
                    sampleRateIndex = info.sampleRateIndex
                    channelConfig = info.channelConfig
                    break
                }
            }
        }

        let targetDuration = entry.duration > 0 ? entry.duration : 6.0
        return HlsSegmentShield.buildSilentAudioReplacementTs(
            sampleRateIndex: sampleRateIndex,
            channelConfig: channelConfig,
            ptsStart90k: ptsStart90k,
            durationSeconds: targetDuration
        )
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.backgroundCompletionHandler?()
            self.backgroundCompletionHandler = nil
        }
    }

    private func finishWithError(id: String, message: String) async {
        updateItem(id: id) {
            $0.status = .failed
            $0.errorMessage = message
        }

        recoveringSegmentsByItem.removeValue(forKey: id)
        activeEdgeSessions.removeValue(forKey: id)?.stop()
        cancelTasks(for: id)

        if let item = downloads.first(where: { $0.id == id }) {
            ToastManager.shared.show(
                title: "Ошибка",
                subtitle: "Не удалось скачать «\(item.title)»",
                icon: "exclamationmark.triangle.fill"
            )
        }
    }

    private func downloadDataDirectly(
        from url: URL,
        headers: [String: String],
        useRecoverySession: Bool = false
    ) async throws -> Data {
        var request = URLRequest(url: url)
        if useRecoverySession {
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        }
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        let targetSession = useRecoverySession ? recoverySession : defaultSession
        let (data, response) = try await targetSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    // MARK: - Playback Preparation & Auto-Repair

    /// Prepares a completed download for playback in `PlayerView`.
    /// Fast-paths valid standard MP4 files (<1 ms), auto-repairs legacy broken fMP4/TS `video.mp4` files,
    /// or returns the local HLS proxy URL if the download is stored as `local.m3u8`.
    func prepareForPlayback(item: DownloadItem) async throws -> URL {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw NSError(domain: "ru.sloosh.download", code: 404, userInfo: [NSLocalizedDescriptionKey: "Директория документов не найдена."])
        }
        let taskDir = docs.appendingPathComponent(item.localDirectory)
        let finalMp4Url = taskDir.appendingPathComponent("video.mp4")
        let m3u8Url = taskDir.appendingPathComponent("local.m3u8")
        let fm = FileManager.default

        if fm.fileExists(atPath: finalMp4Url.path) {
            let container = await Task.detached(priority: .userInitiated) {
                OfflineMediaRemuxer.inspectContainer(at: finalMp4Url)
            }.value

            switch container {
            case .standardMp4:
                return finalMp4Url
            case .fragmentedMp4(hasMoov: true), .mpegTS:
                AppDiagnostics.shared.log("[DownloadManager] Repairing legacy \(container) video.mp4 before playback")
                await finalizeAndAssembleMP4(for: item.id, silent: true)
                if fm.fileExists(atPath: finalMp4Url.path),
                   await OfflineMediaRemuxer.isPlayableStandardMp4(at: finalMp4Url) {
                    return finalMp4Url
                }
                if fm.fileExists(atPath: m3u8Url.path) {
                    return try makeLocalProxyUrl(for: item.localDirectory, fileName: "local.m3u8")
                }
                throw NSError(domain: "ru.sloosh.download", code: 422, userInfo: [NSLocalizedDescriptionKey: "Файл загрузки повреждён. Удалите и скачайте заново."])
            case .fragmentedMp4(hasMoov: false), .unknown:
                AppDiagnostics.shared.log("[DownloadManager] Corrupted video.mp4: \(container)")
                if fm.fileExists(atPath: m3u8Url.path) {
                    try? fm.removeItem(at: finalMp4Url)
                    return try makeLocalProxyUrl(for: item.localDirectory, fileName: "local.m3u8")
                }
                throw NSError(domain: "ru.sloosh.download", code: 422, userInfo: [NSLocalizedDescriptionKey: "Файл загрузки повреждён. Удалите и скачайте заново."])
            }
        }

        if fm.fileExists(atPath: m3u8Url.path) {
            return try makeLocalProxyUrl(for: item.localDirectory, fileName: "local.m3u8")
        }

        // Earlier public builds could expose a completed standalone video.ts
        // or a named MP4. Restore the old direct-file route without moving/
        // deleting media, and use only recognized files within this item.
        let legacyFiles = LocalMediaPathPolicy.legacyStandaloneFiles(
            directory: item.localDirectory, preferredName: item.localPlayableFileName, documents: docs)
        for legacyFile in legacyFiles {
            let container = await Task.detached(priority: .userInitiated) {
                OfflineMediaRemuxer.inspectContainer(at: legacyFile)
            }.value
            switch container {
            case .standardMp4:
                if await OfflineMediaRemuxer.isPlayableStandardMp4(at: legacyFile) { return legacyFile }
            case .mpegTS:
                return legacyFile
            default: continue
            }
        }

        throw NSError(domain: "ru.sloosh.download", code: 404, userInfo: [NSLocalizedDescriptionKey: "Файл видео не найден. Попробуйте скачать заново."])
    }

    private func makeLocalProxyUrl(for localDirectory: String, fileName: String) throws -> URL {
        HlsProxyServer.shared.start(headers: [:], voices: [], subtitles: [], mediaId: "local")
        let port = HlsProxyServer.shared.port.rawValue
        let relative = "\(localDirectory)/\(fileName)"
        guard let encoded = relative.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "http://127.0.0.1:\(port)/local/\(encoded)") else {
            throw NSError(domain: "ru.sloosh.download", code: 500, userInfo: [NSLocalizedDescriptionKey: "Не удалось сформировать локальный адрес видео."])
        }
        return url
    }

    // MARK: - Clean MP4 Assembly & Remuxing

    private nonisolated static func remuxViaAssetReaderFallback(inputUrl: URL, outputUrl: URL, expectedDuration: Double? = nil) async throws {
        let asset = AVURLAsset(url: inputUrl)
        let fm = FileManager.default

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw OfflineMediaRemuxer.RemuxError.noVideoTrack
        }
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []

        let videoTimeRange = try await videoTrack.load(.timeRange)
        var targetDuration = videoTimeRange.duration
        if let expected = expectedDuration, expected > 0 {
            let expectedCM = CMTime(seconds: expected, preferredTimescale: 600)
            if !targetDuration.isNumeric || targetDuration.seconds > (expected * 1.15) || targetDuration.seconds < 1 {
                targetDuration = expectedCM
            }
        }

        let videoFormat = try await videoTrack.load(.formatDescriptions).first
        let audioFormat = try? await audioTracks.first?.load(.formatDescriptions).first

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: outputUrl, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        videoInput.expectsMediaDataInRealTime = false

        guard reader.canAdd(videoOutput), writer.canAdd(videoInput) else {
            throw OfflineMediaRemuxer.RemuxError.writerFailed("AVAssetReader fallback setup failed")
        }
        reader.add(videoOutput)
        writer.add(videoInput)

        var audioOutput: AVAssetReaderTrackOutput?
        var audioInput: AVAssetWriterInput?
        if let audioTrack = audioTracks.first {
            let aOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            aOut.alwaysCopiesSampleData = false
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormat)
            aIn.expectsMediaDataInRealTime = false
            if reader.canAdd(aOut) && writer.canAdd(aIn) {
                reader.add(aOut)
                writer.add(aIn)
                audioOutput = aOut
                audioInput = aIn
            }
        }

        guard reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? OfflineMediaRemuxer.RemuxError.writerFailed("fallback start failed")
        }

        let lock = NSLock()
        var sessionStarted = false
        var sessionStartPts: CMTime = .zero
        var isVideoFinished = false
        var isAudioFinished = (audioInput == nil)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()
            let queue = DispatchQueue(label: "ru.sloosh.exportMuxQueue", qos: .userInitiated)

            group.enter()
            videoInput.requestMediaDataWhenReady(on: queue) {
                while videoInput.isReadyForMoreMediaData {
                    let alreadyDone = lock.withLock { isVideoFinished }
                    if alreadyDone { break }

                    if let sample = videoOutput.copyNextSampleBuffer() {
                        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                        let startPts = lock.withLock { () -> CMTime in
                            if !sessionStarted {
                                sessionStartPts = pts.isValid ? pts : .zero
                                writer.startSession(atSourceTime: sessionStartPts)
                                sessionStarted = true
                            }
                            return sessionStartPts
                        }
                        let relPts = CMTimeSubtract(pts, startPts)
                        if (!targetDuration.isNumeric || relPts <= targetDuration), videoInput.append(sample) {
                            continue
                        }
                    }
                    lock.withLock {
                        if !isVideoFinished {
                            isVideoFinished = true
                            videoInput.markAsFinished()
                            group.leave()
                        }
                    }
                    break
                }
            }

            if let aIn = audioInput, let aOut = audioOutput {
                group.enter()
                aIn.requestMediaDataWhenReady(on: queue) {
                    while aIn.isReadyForMoreMediaData {
                        let alreadyDone = lock.withLock { isAudioFinished }
                        if alreadyDone { break }

                        if let sample = aOut.copyNextSampleBuffer() {
                            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                            let startPts = lock.withLock { () -> CMTime in
                                if !sessionStarted {
                                    sessionStartPts = pts.isValid ? pts : .zero
                                    writer.startSession(atSourceTime: sessionStartPts)
                                    sessionStarted = true
                                }
                                return sessionStartPts
                            }
                            let relPts = CMTimeSubtract(pts, startPts)
                            if (!targetDuration.isNumeric || relPts <= targetDuration), aIn.append(sample) {
                                continue
                            }
                        }
                        lock.withLock {
                            if !isAudioFinished {
                                isAudioFinished = true
                                aIn.markAsFinished()
                                group.leave()
                            }
                        }
                        break
                    }
                }
            }

            group.notify(queue: queue) {
                continuation.resume()
            }
        }

        await writer.finishWriting()
        let size = ((try? fm.attributesOfItem(atPath: outputUrl.path))?[.size] as? Int64) ?? 0
        if writer.status == .completed && fm.fileExists(atPath: outputUrl.path) && size > 1000 {
            return
        }

        // Last-resort AVAssetExportSession on local file (NOT HTTP m3u8)
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
            try? fm.removeItem(at: outputUrl)
            if let exportSession = AVAssetExportSession(asset: asset, presetName: preset) {
                exportSession.outputURL = outputUrl
                exportSession.outputFileType = .mp4
                exportSession.shouldOptimizeForNetworkUse = true
                await exportSession.export()
                let s = ((try? fm.attributesOfItem(atPath: outputUrl.path))?[.size] as? Int64) ?? 0
                if exportSession.status == .completed && s > 1000 {
                    return
                }
            }
        }

        throw OfflineMediaRemuxer.RemuxError.writerFailed("AVAssetReader fallback failed")
    }

    private nonisolated static func availableDiskBytes(at url: URL) -> Int64 {
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let avail = values.volumeAvailableCapacityForImportantUsage {
            return avail
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
           let free = attrs[.systemFreeSize] as? Int64 {
            return free
        }
        return Int64.max
    }

    private nonisolated static func assembleSegmentsIntoMp4(
        taskDir: URL,
        outputUrl: URL
    ) async throws -> Bool {
        let fm = FileManager.default
        let manifestUrl = taskDir.appendingPathComponent("manifest.json")
        let manifest = (try? Data(contentsOf: manifestUrl)).flatMap { try? JSONDecoder().decode(DownloadManifest.self, from: $0) }

        var videoSegments: [OfflineMediaRemuxer.SegmentInput] = []
        var audioSegments: [OfflineMediaRemuxer.SegmentInput] = []
        var videoInitUrl: URL? = nil
        var audioInitUrl: URL? = nil
        var keyCache: [String: Data] = [:]

        func loadKey(_ name: String?) -> Data? {
            guard let name, !name.isEmpty else { return nil }
            if let cached = keyCache[name] { return cached }
            if let data = try? Data(contentsOf: taskDir.appendingPathComponent(name)), data.count == 16 {
                keyCache[name] = data
                return data
            }
            return nil
        }

        if let manifest, !manifest.entries.isEmpty {
            for entry in manifest.entries {
                let segUrl = taskDir.appendingPathComponent(entry.fileName)
                guard fm.fileExists(atPath: segUrl.path) else { throw OfflineHLSPackage.Invalid.incomplete }
                let segInput = OfflineMediaRemuxer.SegmentInput(
                    url: segUrl,
                    mediaSequence: entry.mediaSequence,
                    keyData: loadKey(entry.keyFileName),
                    ivData: OfflineMediaRemuxer.hexToData(entry.keyIvHex),
                    isDiscontinuity: entry.isDiscontinuity
                )
                if entry.trackKind == "audio" {
                    audioSegments.append(segInput)
                    if audioInitUrl == nil, let initName = entry.initFileName {
                        let candidate = taskDir.appendingPathComponent(initName)
                        if fm.fileExists(atPath: candidate.path) { audioInitUrl = candidate }
                    }
                } else {
                    videoSegments.append(segInput)
                    if videoInitUrl == nil, let initName = entry.initFileName {
                        let candidate = taskDir.appendingPathComponent(initName)
                        if fm.fileExists(atPath: candidate.path) { videoInitUrl = candidate }
                    }
                }
            }
        } else {
            // Legacy folder scan (segment_0.ts, segment_1.ts, ...)
            let files = (try? fm.contentsOfDirectory(atPath: taskDir.path)) ?? []
            let sortedSegs = files.filter { Self.isSegmentFileName($0) }.sorted { a, b in
                let numA = Int(a.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()) ?? 0
                let numB = Int(b.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()) ?? 0
                return numA < numB
            }
            let legacyKey = loadKey("key.bin")
            for (idx, segName) in sortedSegs.enumerated() {
                let segUrl = taskDir.appendingPathComponent(segName)
                videoSegments.append(OfflineMediaRemuxer.SegmentInput(
                    url: segUrl,
                    mediaSequence: idx,
                    keyData: legacyKey,
                    ivData: nil,
                    isDiscontinuity: false
                ))
            }
            let legacyInit = taskDir.appendingPathComponent("init.mp4")
            if fm.fileExists(atPath: legacyInit.path) {
                videoInitUrl = legacyInit
            }
        }

        guard let firstVideoSeg = videoSegments.first else {
            throw OfflineMediaRemuxer.RemuxError.invalidInput("no segment files on disk")
        }

        let firstDecrypted = try OfflineMediaRemuxer.loadDecryptedSegmentData(firstVideoSeg)
        let videoInitData = videoInitUrl.flatMap { try? Data(contentsOf: $0) }
        let audioInitData = audioInitUrl.flatMap { try? Data(contentsOf: $0) }
        let isFmp4 = (videoInitData.map { OfflineMediaRemuxer.isIsoBmffData($0) } == true)
            || OfflineMediaRemuxer.isIsoBmffData(firstDecrypted)

        if isFmp4 {
            guard let vInit = videoInitData, OfflineMediaRemuxer.isIsoBmffData(vInit) else {
                // Segments start with ftyp+moov themselves? Check firstDecrypted
                if OfflineMediaRemuxer.isIsoBmffData(firstDecrypted) {
                    let tempStitched = fm.temporaryDirectory.appendingPathComponent("stitched_\(UUID().uuidString).mp4")
                    defer { try? fm.removeItem(at: tempStitched) }
                    fm.createFile(atPath: tempStitched.path, contents: nil)
                    if let fh = try? FileHandle(forWritingTo: tempStitched) {
                        defer { try? fh.close() }
                        for seg in videoSegments {
                            let decrypted = try OfflineMediaRemuxer.loadDecryptedSegmentData(seg)
                            try fh.write(contentsOf: decrypted)
                        }
                    }
                    do {
                        try await OfflineMediaRemuxer.remuxSingleFmp4File(inputUrl: tempStitched, outputUrl: outputUrl)
                    } catch {
                        try await remuxViaAssetReaderFallback(inputUrl: tempStitched, outputUrl: outputUrl, expectedDuration: manifest?.totalDuration)
                    }
                    return await OfflineMediaRemuxer.isPlayableStandardMp4(at: outputUrl)
                }
                throw OfflineMediaRemuxer.RemuxError.invalidInput("missing fMP4 init segment")
            }

            do {
                try await OfflineMediaRemuxer.remuxFmp4(
                    videoInitData: vInit,
                    videoSegments: videoSegments,
                    audioInitData: audioInitData,
                    audioSegments: audioSegments,
                    outputUrl: outputUrl
                )
            } catch {
                AppDiagnostics.shared.log("[DownloadManager] Pure-Swift fMP4 remux failed (\(DiagnosticLogPrivacy.errorSummary(error))); trying AVAssetReader fallback...")
                guard audioSegments.isEmpty else { throw error }
                let tempStitched = fm.temporaryDirectory.appendingPathComponent("stitched_\(UUID().uuidString).mp4")
                defer { try? fm.removeItem(at: tempStitched) }
                fm.createFile(atPath: tempStitched.path, contents: nil)
                if let fh = try? FileHandle(forWritingTo: tempStitched) {
                    defer { try? fh.close() }
                    try fh.write(contentsOf: vInit)
                    for seg in videoSegments {
                        let decrypted = try OfflineMediaRemuxer.loadDecryptedSegmentData(seg)
                        try fh.write(contentsOf: decrypted)
                    }
                }
                try await remuxViaAssetReaderFallback(inputUrl: tempStitched, outputUrl: outputUrl, expectedDuration: manifest?.totalDuration)
            }

            return await OfflineMediaRemuxer.isPlayableStandardMp4(at: outputUrl, requireAudio: !audioSegments.isEmpty)
        } else if OfflineMediaRemuxer.isMpegTSData(firstDecrypted) {
            try await OfflineMediaRemuxer.remuxMpegTS(
                videoSegments: videoSegments,
                audioSegments: audioSegments,
                outputUrl: outputUrl
            )
            return await OfflineMediaRemuxer.isPlayableStandardMp4(at: outputUrl, requireAudio: !audioSegments.isEmpty)
        } else {
            let hex = firstDecrypted.prefix(16).map { String(format: "%02x", $0) }.joined()
            throw OfflineMediaRemuxer.RemuxError.invalidInput("unrecognized segment header \(hex)")
        }
    }

    func finalizeAndAssembleMP4(for itemId: String, silent: Bool = false) async {
        activeEdgeSessions.removeValue(forKey: itemId)?.stop()
        guard !assemblingItemIds.contains(itemId) else { return }
        assemblingItemIds.insert(itemId)
        defer { assemblingItemIds.remove(itemId) }

        guard let item = downloads.first(where: { $0.id == itemId }) else { return }
        let localDirectory = item.localDirectory
        let itemTitle = item.title

        enum AssemblyOutcome {
            case alreadyAssembled(Int64)
            case assembledMp4(Int64)
            case readyLocalHls(Int64)
            case incomplete
            case skipped
        }

        let outcome: AssemblyOutcome = await Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return .skipped }
            let taskDir = docs.appendingPathComponent(localDirectory)
            let finalMp4Url = taskDir.appendingPathComponent("video.mp4")

            // Case A: video.mp4 already exists on disk — verify it is truly a clean playable standard MP4!
            if fm.fileExists(atPath: finalMp4Url.path) {
                let container = OfflineMediaRemuxer.inspectContainer(at: finalMp4Url)
                switch container {
                case .standardMp4:
                    if let size = (try? fm.attributesOfItem(atPath: finalMp4Url.path)[.size]) as? Int64, size > 1000 {
                        return .alreadyAssembled(size)
                    }
                case .fragmentedMp4(hasMoov: true), .mpegTS:
                    let existingSize = (try? fm.attributesOfItem(atPath: finalMp4Url.path)[.size]) as? Int64 ?? 0
                    let free = Self.availableDiskBytes(at: docs)
                    guard free > existingSize + 100_000_000 else {
                        AppDiagnostics.shared.log("[DownloadManager] Insufficient space to repair")
                        return .skipped
                    }
                    let tempOut = taskDir.appendingPathComponent("video_assembling.mp4")
                    try? fm.removeItem(at: tempOut)
                    do {
                        if case .mpegTS = container {
                            let seg = OfflineMediaRemuxer.SegmentInput(url: finalMp4Url, mediaSequence: 0, keyData: nil, ivData: nil, isDiscontinuity: false)
                            try await OfflineMediaRemuxer.remuxMpegTS(videoSegments: [seg], outputUrl: tempOut)
                        } else {
                            do {
                                try await OfflineMediaRemuxer.remuxSingleFmp4File(inputUrl: finalMp4Url, outputUrl: tempOut)
                            } catch {
                                try await Self.remuxViaAssetReaderFallback(inputUrl: finalMp4Url, outputUrl: tempOut)
                            }
                        }
                        if await OfflineMediaRemuxer.isPlayableStandardMp4(at: tempOut),
                           let newSize = (try? fm.attributesOfItem(atPath: tempOut.path)[.size]) as? Int64,
                           newSize > 1000 {
                            try? fm.removeItem(at: finalMp4Url)
                            try fm.moveItem(at: tempOut, to: finalMp4Url)
                            try? fm.removeItem(at: taskDir.appendingPathComponent(".repair_attempted"))
                            AppDiagnostics.shared.log("[DownloadManager] Auto-repaired broken video.mp4 -> clean standard MP4 (\(newSize) bytes)")
                            return .assembledMp4(newSize)
                        }
                    } catch {
                        AppDiagnostics.shared.log("[DownloadManager] Auto-repair failed: \(DiagnosticLogPrivacy.errorSummary(error))")
                    }
                    try? fm.removeItem(at: tempOut)
                    try? Data().write(to: taskDir.appendingPathComponent(".repair_attempted"))
                    return .skipped
                case .fragmentedMp4(hasMoov: false), .unknown:
                    // If segments are still present, remove corrupted mp4 and fall through to segment assembly
                    let files = (try? fm.contentsOfDirectory(atPath: taskDir.path)) ?? []
                    if files.contains(where: { Self.isSegmentFileName($0) }) {
                        try? fm.removeItem(at: finalMp4Url)
                    } else {
                        try? Data().write(to: taskDir.appendingPathComponent(".repair_attempted"))
                        return .skipped
                    }
                }
            }

            // Case B: Assemble downloaded HLS segments (MPEG-TS or fMP4, muxed or split video+audio) into clean MP4
            func verifyPackage() throws {
                let manifestURL = taskDir.appendingPathComponent("manifest.json")
                let manifest: DownloadManifest?
                if fm.fileExists(atPath: manifestURL.path) {
                    manifest = try JSONDecoder().decode(DownloadManifest.self, from: Data(contentsOf: manifestURL))
                } else {
                    manifest = nil // Legacy: require its on-disk playlist tree to be self-contained.
                }
                try OfflineHLSPackage.validate(directory: taskDir, manifest: manifest)
            }
            do { try verifyPackage() } catch { return .incomplete }
            let files = (try? fm.contentsOfDirectory(atPath: taskDir.path)) ?? []
            let segmentFiles = files.filter { Self.isSegmentFileName($0) }
            guard !segmentFiles.isEmpty else { return .skipped }

            let totalSegmentBytes = Self.directorySizeBytes(in: taskDir, files: segmentFiles)
            let freeBytes = Self.availableDiskBytes(at: docs)

            if totalSegmentBytes > 0 && freeBytes < (totalSegmentBytes + 100_000_000) {
                AppDiagnostics.shared.log("[DownloadManager] Low disk space for MP4 remux (\(freeBytes / 1_000_000) MB free, need \(totalSegmentBytes / 1_000_000) MB). Keeping playable local.m3u8.")
                try? Data().write(to: taskDir.appendingPathComponent(".remux_attempted"))
                return .readyLocalHls(totalSegmentBytes)
            }

            let tempOut = taskDir.appendingPathComponent("video_assembling.mp4")
            try? fm.removeItem(at: tempOut)

            do {
                let valid = try await Self.assembleSegmentsIntoMp4(taskDir: taskDir, outputUrl: tempOut)
                if valid,
                   let exactSize = (try? fm.attributesOfItem(atPath: tempOut.path)[.size]) as? Int64,
                   exactSize > 1000 {
                    try? fm.removeItem(at: finalMp4Url)
                    try fm.moveItem(at: tempOut, to: finalMp4Url)

                    // Only delete raw segments & playlists AFTER the clean standard MP4 passed playability validation!
                    let cleanupFiles = (try? fm.contentsOfDirectory(atPath: taskDir.path)) ?? []
                    for f in cleanupFiles where f != "video.mp4" && f != "poster.jpg" {
                        try? fm.removeItem(at: taskDir.appendingPathComponent(f))
                    }
                    AppDiagnostics.shared.log("[DownloadManager] Successfully remuxed and validated clean video.mp4 (\(exactSize) bytes)")
                    return .assembledMp4(exactSize)
                }
            } catch {
                AppDiagnostics.shared.log("[DownloadManager] Remux failed: \(DiagnosticLogPrivacy.errorSummary(error)). Preserving local.m3u8 intact.")
            }

            // Remux failed or failed validation: NEVER leave a broken video.mp4, preserve local.m3u8 + segments!
            try? fm.removeItem(at: tempOut)
            try? Data().write(to: taskDir.appendingPathComponent(".remux_attempted"))
            do { try verifyPackage() } catch { return .incomplete }
            return .readyLocalHls(totalSegmentBytes)
        }.value

        switch outcome {
        case .alreadyAssembled(let size):
            updateItem(id: itemId) {
                $0.localPlayableFileName = "video.mp4"
                $0.downloadedBytes = size
                $0.totalBytes = size
                $0.status = .completed
                $0.progress = 1.0
            }
        case .assembledMp4(let exactSize):
            updateItem(id: itemId) {
                $0.localPlayableFileName = "video.mp4"
                $0.downloadedBytes = exactSize
                $0.totalBytes = exactSize
                $0.status = .completed
                $0.progress = 1.0
            }
            if !silent {
                ToastManager.shared.show(
                    title: "Загрузка завершена",
                    subtitle: "«\(itemTitle)» сохранено",
                    icon: "checkmark.circle.fill"
                )
            }
        case .readyLocalHls(let totalSegmentBytes):
            updateItem(id: itemId) {
                $0.localPlayableFileName = "local.m3u8"
                $0.downloadedBytes = totalSegmentBytes
                $0.totalBytes = totalSegmentBytes
                $0.status = .completed
                $0.progress = 1.0
            }
            if !silent {
                ToastManager.shared.show(
                    title: "Загрузка завершена",
                    subtitle: "«\(itemTitle)» сохранено",
                    icon: "checkmark.circle.fill"
                )
            }
        case .incomplete:
            downloadedSegmentsCache.removeValue(forKey: itemId)
            if silent {
                updateItem(id: itemId) {
                    $0.status = .failed
                    $0.errorMessage = "Загрузка неполная. Возобновите скачивание."
                }
            } else {
                await finishWithError(id: itemId, message: "Загрузка неполная. Возобновите скачивание.")
            }
        case .skipped:
            break
        }
    }

    // MARK: - Export as Clean Standard MP4 & Save to Photos

    func exportAsMP4(item: DownloadItem) async throws -> URL {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw NSError(domain: "ru.sloosh.download", code: 404, userInfo: [NSLocalizedDescriptionKey: "Директория документов не найдена"])
        }
        let taskDir = docs.appendingPathComponent(item.localDirectory)
        let finalMp4Url = taskDir.appendingPathComponent("video.mp4")
        let fm = FileManager.default

        var filename = item.title
        if let season = item.season, let episode = item.episode {
            filename += " S\(String(format: "%02d", season))E\(String(format: "%02d", episode))"
        }
        if let voice = item.translationName, !voice.isEmpty {
            filename += " (\(voice))"
        }
        let invalidChars = CharacterSet(charactersIn: "\\/:*?\"<>|")
        filename = filename.components(separatedBy: invalidChars).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if filename.isEmpty {
            filename = "video_\(item.id)"
        }

        let tempDir = FileManager.default.temporaryDirectory
        let exportUrl = tempDir.appendingPathComponent("\(filename).mp4")
        try? fm.removeItem(at: exportUrl)

        // 1. If video.mp4 exists, verify or auto-repair it so Photos/Files ALWAYS get a clean standard MP4
        if fm.fileExists(atPath: finalMp4Url.path) {
            let container = await Task.detached(priority: .userInitiated) {
                OfflineMediaRemuxer.inspectContainer(at: finalMp4Url)
            }.value

            if container != .standardMp4 {
                AppDiagnostics.shared.log("[DownloadManager] exportAsMP4 detected non-standard video.mp4 (\(container)); repairing before export...")
                try? fm.removeItem(at: taskDir.appendingPathComponent(".repair_attempted"))
                await finalizeAndAssembleMP4(for: item.id, silent: true)
            }

            if fm.fileExists(atPath: finalMp4Url.path),
               await OfflineMediaRemuxer.isPlayableStandardMp4(at: finalMp4Url) {
                try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.copyItem(at: finalMp4Url, to: exportUrl)
                }.value
                return exportUrl
            }

            if !fm.fileExists(atPath: taskDir.appendingPathComponent("local.m3u8").path) {
                throw NSError(domain: "ru.sloosh.export", code: 422, userInfo: [NSLocalizedDescriptionKey: "Файл загрузки повреждён. Удалите и скачайте заново."])
            }
        }

        // 2. If segments / local.m3u8 exist, assemble directly into a clean standard MP4 via OfflineMediaRemuxer
        let files = (try? fm.contentsOfDirectory(atPath: taskDir.path)) ?? []
        if files.contains(where: { Self.isSegmentFileName($0) }) {
            let built: Bool = try await Task.detached(priority: .userInitiated) {
                try await Self.assembleSegmentsIntoMp4(taskDir: taskDir, outputUrl: exportUrl)
            }.value
            if built && fm.fileExists(atPath: exportUrl.path) {
                return exportUrl
            }
        }

        // 3. Fallback: any other valid standard .mp4 in taskDir
        if let firstMp4 = files.first(where: { $0.hasSuffix(".mp4") && $0 != "video_assembling.mp4" }) {
            let srcUrl = taskDir.appendingPathComponent(firstMp4)
            if await OfflineMediaRemuxer.isPlayableStandardMp4(at: srcUrl) {
                try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.copyItem(at: srcUrl, to: exportUrl)
                }.value
                return exportUrl
            }
        }

        throw NSError(domain: "ru.sloosh.export", code: 404, userInfo: [NSLocalizedDescriptionKey: "Не удалось подготовить MP4-файл. Попробуйте скачать видео заново."])
    }

    func saveToPhotos(item: DownloadItem) async throws {
        let mp4Url = try await exportAsMP4(item: item)
        defer {
            try? FileManager.default.removeItem(at: mp4Url)
        }

        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(domain: "ru.sloosh.photos", code: 403, userInfo: [NSLocalizedDescriptionKey: "Нет разрешения на сохранение в Фото. Разрешите доступ к Фото в Настройках iPhone."])
        }

        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: mp4Url)
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        return indices.contains(index) ? self[index] : nil
    }
}
