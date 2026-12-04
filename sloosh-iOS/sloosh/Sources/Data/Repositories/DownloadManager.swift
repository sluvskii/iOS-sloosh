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
    var preferredQuality: VideoQualityPreference
    let addedAt: Date
    var errorMessage: String?

    // MARK: - Custom Codable for backward compatibility
    // preferredQuality was added later, so existing JSON may not have it.
    enum CodingKeys: String, CodingKey {
        case id, kpId, title, season, episode, episodeTitle, mediaType, posterUrl
        case localDirectory, localPlayableFileName, progress, status
        case downloadedBytes, totalBytes, translationName, iframeUrl
        case directStreamUrl, customHeaders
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
        addedAt: Date
    ) {
        self.id = id; self.kpId = kpId; self.title = title; self.season = season; self.episode = episode
        self.episodeTitle = episodeTitle; self.mediaType = mediaType; self.posterUrl = posterUrl
        self.localDirectory = localDirectory; self.localPlayableFileName = localPlayableFileName
        self.progress = progress; self.status = status; self.downloadedBytes = downloadedBytes; self.totalBytes = totalBytes
        self.translationName = translationName; self.iframeUrl = iframeUrl
        self.preferredQuality = preferredQuality; self.directStreamUrl = directStreamUrl
        self.customHeaders = customHeaders; self.addedAt = addedAt; self.errorMessage = nil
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
        // Backward compatibility: field may not exist in older saved files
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
        
        let tsUrl = dirUrl.appendingPathComponent("video.ts")
        if FileManager.default.fileExists(atPath: tsUrl.path) {
            return tsUrl
        }
        
        let m3u8Url = dirUrl.appendingPathComponent("local.m3u8")
        if FileManager.default.fileExists(atPath: m3u8Url.path) {
            let relative = "\(localDirectory)/local.m3u8"
            guard let encoded = relative.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
            return URL(string: "http://127.0.0.1:8181/local/\(encoded)")
        }
        
        let fallbackNamed = dirUrl.appendingPathComponent(localPlayableFileName)
        if FileManager.default.fileExists(atPath: fallbackNamed.path) {
            let relative = "\(localDirectory)/\(localPlayableFileName)"
            guard let encoded = relative.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
            return URL(string: "http://127.0.0.1:8181/local/\(encoded)")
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
    
    private let saveKey = "sloosh_downloads"
    private let dataStore = JSONDataStore<[DownloadItem]>(fileName: "downloads")
    
    private var session: URLSession!
    private var activeManifests: [String: DownloadManifest] = [:]
    private var downloadedSegmentsCache: [String: Set<Int>] = [:]
    
    // Concurrent segment limit
    private let concurrencyLimit = 4
    
    // Fallback URLSession for initial metadata parsing
    private lazy var defaultSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        let delegate = TrustAllSessionDelegate()
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }()
    
    var backgroundCompletionHandler: (() -> Void)?
    
    private var assemblingItemIds = Set<String>()
    private var isRecalculatingDiskSizes = false
    
    private override init() {
        super.init()
        
        let config = URLSessionConfiguration.background(withIdentifier: "com.sloosh.downloads.bg")
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        // iOS requires background session delegate to run on a background queue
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
                    if let attrs = try? fm.attributesOfItem(atPath: finalMp4.path),
                       let s = attrs[.size] as? Int64, s > 0 {
                        if item.totalBytes != s || item.localPlayableFileName != "video.mp4" {
                            updatedSizes[item.id] = (s, "video.mp4")
                        }
                    }
                } else if let files = try? fm.contentsOfDirectory(atPath: taskDir.path), files.contains(where: { $0.hasPrefix("segment_") }) {
                    // Only attempt silent assembly if item hasn't already settled on local.m3u8
                    if item.localPlayableFileName != "local.m3u8" {
                        await DownloadManager.shared.finalizeAndAssembleMP4(for: item.id, silent: true)
                    }
                    if !fm.fileExists(atPath: finalMp4.path) {
                        var totalDisk: Int64 = 0
                        for f in files {
                            if let attrs = try? fm.attributesOfItem(atPath: taskDir.appendingPathComponent(f).path),
                               let s = attrs[.size] as? Int64 {
                                totalDisk += s
                            }
                        }
                        let playableName = fm.fileExists(atPath: taskDir.appendingPathComponent("local.m3u8").path)
                            ? "local.m3u8"
                            : (item.localPlayableFileName ?? "local.m3u8")
                        if totalDisk > 0 && (item.totalBytes != totalDisk || item.localPlayableFileName != playableName) {
                            updatedSizes[item.id] = (totalDisk, playableName)
                        }
                    }
                } else if let files = try? fm.contentsOfDirectory(atPath: taskDir.path), !files.isEmpty {
                    var totalDisk: Int64 = 0
                    for f in files {
                        if let attrs = try? fm.attributesOfItem(atPath: taskDir.appendingPathComponent(f).path),
                           let s = attrs[.size] as? Int64 {
                            totalDisk += s
                        }
                    }
                    let playableName = item.localPlayableFileName ?? files.first(where: { $0.hasSuffix(".mp4") }) ?? "video.mp4"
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
        
        // Resume pending/downloading
        for item in downloads where item.status == .downloading || item.status == .pending {
            resumeDownload(id: item.id)
        }
    }
    
    private func processLoadedDownloads(_ list: [DownloadItem]) -> [DownloadItem] {
        return list.map { item in
            if item.status == .downloading || item.status == .pending {
                var updated = item
                updated.status = .paused // Mark as paused until resumed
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
        customHeaders: [String: String]? = nil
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
        
        var item: DownloadItem
        if let existingIdx = downloads.firstIndex(where: { $0.id == itemId }) {
            downloads[existingIdx].status = .pending
            downloads[existingIdx].progress = 0.0
            downloads[existingIdx].errorMessage = nil
            downloads[existingIdx].iframeUrl = iframeUrl
            downloads[existingIdx].directStreamUrl = directStreamUrl
            downloads[existingIdx].customHeaders = customHeaders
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
            
            if FileManager.default.fileExists(atPath: manifestUrl.path) {
                if let data = try? Data(contentsOf: manifestUrl),
                   let manifest = try? JSONDecoder().decode(DownloadManifest.self, from: data) {
                    self.activeManifests[id] = manifest
                    await self.enqueueNextBatch(for: id)
                    return
                }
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
        
        session.getAllTasks { tasks in
            for task in tasks {
                if let desc = task.taskDescription, desc.starts(with: "\(id)|") {
                    task.cancel()
                }
            }
        }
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
        activeManifests.removeValue(forKey: id)
        downloadedSegmentsCache.removeValue(forKey: id)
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
    
    private func prepareAndEnqueue(itemId: String, item: DownloadItem, preferredQuality: VideoQualityPreference) async {
        updateItem(id: itemId) {
            $0.status = .downloading
            $0.errorMessage = nil
        }
        
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let taskDir = docs.appendingPathComponent(item.localDirectory)
        try? FileManager.default.createDirectory(at: taskDir, withIntermediateDirectories: true)
        
        if let posterStr = item.posterUrl, let posterUrl = URL(string: posterStr) {
            let posterFile = taskDir.appendingPathComponent("poster.jpg")
            if !FileManager.default.fileExists(atPath: posterFile.path) {
                if let posterData = try? await downloadDataDirectly(from: posterUrl, headers: [:]) {
                    try? posterData.write(to: posterFile)
                }
            }
        }
        
        var streamUrlString: String = ""
        var headers: [String: String] = [:]
        
        // 1. Prioritize directStreamUrl if provided (e.g. Source 2 / Collaps)
        if let direct = item.directStreamUrl, !direct.isEmpty {
            streamUrlString = direct
            headers = item.customHeaders ?? CollapsRepository.streamHeaders
        } else if !item.iframeUrl.isEmpty {
            // 2. Primary Source (Alloha) via runtime resolver
            _ = await AllohaRepository.shared.ensureTokensLoaded()
            let resolver = AllohaRuntimeResolver()
            var resolved: [String: Any]? = nil
            do {
                resolved = try await resolver.resolve(iframeUrl: item.iframeUrl)
            } catch {
                AppDiagnostics.shared.log("[DownloadManager] Alloha resolver error for \(itemId): \(error.localizedDescription)")
            }
            
            if let resolved {
                var resolvedStreamUrl = (resolved["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let audioVariants = (resolved["audioVariants"] as? [[String: Any]]) ?? []
                if let matchingVariant = audioVariants.first(where: { variant in
                    let title = (variant["title"] as? String) ?? ""
                    return allohaTranslationNamesMatch(title, item.translationName)
                }), let variantUrl = (matchingVariant["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !variantUrl.isEmpty {
                    resolvedStreamUrl = variantUrl
                }
                streamUrlString = resolvedStreamUrl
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
            }
        }
        
        // 3. Multi-source fallback: if primary stream was not resolved, try Collaps automatically
        if streamUrlString.isEmpty {
            AppDiagnostics.shared.log("[DownloadManager] Primary stream empty, attempting Collaps fallback for item \(itemId)...")
            let isTv = item.season != nil
            if let collaps = try? await CollapsRepository.shared.fetchMedia(
                kpId: item.kpId > 0 ? item.kpId : nil,
                title: item.title,
                isTv: isTv
            ) {
                let res = collaps.apiResult
                var fallbackUrl: String? = nil
                if let s = item.season, let e = item.episode {
                    if let sObj = res.seasons.first(where: { $0.season == s }),
                       let epObj = sObj.episodes.first(where: { $0.episode == e }) {
                        fallbackUrl = epObj.translations.first(where: { allohaTranslationNamesMatch($0.name, item.translationName) })?.streamUrl
                            ?? epObj.translations.first?.streamUrl
                    }
                } else if let movie = res.movie {
                    fallbackUrl = movie.translations.first(where: { allohaTranslationNamesMatch($0.name, item.translationName) })?.streamUrl
                        ?? movie.translations.first?.streamUrl
                }
                if let fallbackUrl, !fallbackUrl.isEmpty {
                    streamUrlString = fallbackUrl
                    headers = CollapsRepository.streamHeaders
                    updateItem(id: itemId) {
                        $0.directStreamUrl = fallbackUrl
                        $0.customHeaders = headers
                    }
                }
            }
        }
        
        guard !streamUrlString.isEmpty, let targetUrl = URL(string: streamUrlString) else {
            await finishWithError(id: itemId, message: "Не удалось получить источник видео")
            return
        }
        
        // 4. Handle Direct MP4 Video Stream
        let isDirectMp4 = targetUrl.pathExtension.lowercased() == "mp4" && !streamUrlString.lowercased().contains(".m3u8")
        if isDirectMp4 {
            var request = URLRequest(url: targetUrl)
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            if request.value(forHTTPHeaderField: "User-Agent") == nil {
                request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
            }
            let task = session.downloadTask(with: request)
            task.taskDescription = "\(itemId)|direct|0|\(item.localDirectory)"
            task.resume()
            return
        }
        
        // 5. Handle HLS Stream (M3U8)
        let playlistData: Data
        do {
            playlistData = try await downloadDataDirectly(from: targetUrl, headers: headers)
        } catch {
            await finishWithError(id: itemId, message: "Не удалось загрузить плейлист")
            return
        }
        
        guard let playlistContent = String(data: playlistData, encoding: .utf8) else {
            await finishWithError(id: itemId, message: "Ошибка декодирования плейлиста")
            return
        }
        
        var mediaPlaylistUrl = targetUrl
        var mediaPlaylistContent = playlistContent
        
        if playlistContent.contains("#EXT-X-STREAM-INF") {
            if let chosenUrl = chooseMediaPlaylistUrl(from: playlistContent, baseUrl: targetUrl, preferredQuality: preferredQuality) {
                mediaPlaylistUrl = chosenUrl
                if chosenUrl != targetUrl {
                    do {
                        let subData = try await downloadDataDirectly(from: chosenUrl, headers: headers)
                        if let subStr = String(data: subData, encoding: .utf8) {
                            mediaPlaylistContent = subStr
                        }
                    } catch {
                        await finishWithError(id: itemId, message: "Ошибка загрузки дорожки качества")
                        return
                    }
                }
            }
        }
        
        let filteredPlaylist = PlaybackHlsRewriter.rewriteMediaPlaylist(
            content: mediaPlaylistContent,
            baseUrl: mediaPlaylistUrl,
            isCollaps: headers["Referer"]?.contains("kinokrad") == true
        ) { $0 }
        let lines = filteredPlaylist.components(separatedBy: .newlines)
        var segmentUrls: [URL] = []
        var segmentLines: [Int] = []
        var keyUrl: URL? = nil
        var keyLineIndex: Int? = nil
        var initMapUrl: URL? = nil
        var initMapLineIndex: Int? = nil
        
        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            
            if trimmed.hasPrefix("#EXT-X-KEY:") {
                if trimmed.contains("METHOD=NONE") {
                    keyUrl = nil
                    keyLineIndex = nil
                } else if let range = trimmed.range(of: #"URI="([^"]+)""#, options: .regularExpression) {
                    let match = String(trimmed[range])
                    let uriString = match.replacingOccurrences(of: "URI=\"", with: "").replacingOccurrences(of: "\"", with: "")
                    if !uriString.isEmpty {
                        keyUrl = uriString.hasPrefix("http") ? URL(string: uriString) : URL(string: uriString, relativeTo: mediaPlaylistUrl)
                        keyLineIndex = i
                    }
                }
            } else if trimmed.hasPrefix("#EXT-X-MAP:") {
                if let range = trimmed.range(of: #"URI="([^"]+)""#, options: .regularExpression) {
                    let match = String(trimmed[range])
                    let uriString = match.replacingOccurrences(of: "URI=\"", with: "").replacingOccurrences(of: "\"", with: "")
                    if !uriString.isEmpty {
                        initMapUrl = uriString.hasPrefix("http") ? URL(string: uriString) : URL(string: uriString, relativeTo: mediaPlaylistUrl)
                        initMapLineIndex = i
                    }
                }
            } else if trimmed.hasPrefix("#") {
                continue
            } else {
                if let url = URL(string: trimmed, relativeTo: mediaPlaylistUrl) {
                    segmentUrls.append(url)
                    segmentLines.append(i)
                }
            }
        }
        
        if segmentUrls.isEmpty {
            await finishWithError(id: itemId, message: "Плейлист не содержит фрагментов")
            return
        }
        
        updateItem(id: itemId) { $0.totalBytes = Int64(segmentUrls.count) }
        
        // Download decryption key if present
        if let keyUrl {
            do {
                let keyData = try await downloadDataDirectly(from: keyUrl, headers: headers)
                let keyFile = taskDir.appendingPathComponent("key.bin")
                try keyData.write(to: keyFile, options: [.atomic, .completeFileProtection])
                var rv = URLResourceValues()
                rv.isExcludedFromBackup = true
                var mutableKeyFile = keyFile
                try mutableKeyFile.setResourceValues(rv)
            } catch {
                AppDiagnostics.shared.log("[DownloadManager] Failed to fetch key: \(error.localizedDescription)")
            }
        }
        
        // Download fMP4 init segment if present
        if let initMapUrl {
            do {
                let initData = try await downloadDataDirectly(from: initMapUrl, headers: headers)
                let initFile = taskDir.appendingPathComponent("init.mp4")
                try initData.write(to: initFile, options: [.atomic, .completeFileProtection])
                var rv = URLResourceValues()
                rv.isExcludedFromBackup = true
                var mutableInitFile = initFile
                try mutableInitFile.setResourceValues(rv)
            } catch {
                AppDiagnostics.shared.log("[DownloadManager] Failed to fetch init map: \(error.localizedDescription)")
            }
        }
        
        var rewrittenLines = lines
        if let keyLineIndex, let originalKeyLine = rewrittenLines[safe: keyLineIndex] {
            if let range = originalKeyLine.range(of: #"URI="([^"]+)""#, options: .regularExpression) {
                var modifiedLine = originalKeyLine
                modifiedLine.replaceSubrange(range, with: "URI=\"key.bin\"")
                rewrittenLines[keyLineIndex] = modifiedLine
            }
        }
        if let initMapLineIndex, let originalInitLine = rewrittenLines[safe: initMapLineIndex] {
            if let range = originalInitLine.range(of: #"URI="([^"]+)""#, options: .regularExpression) {
                var modifiedLine = originalInitLine
                modifiedLine.replaceSubrange(range, with: "URI=\"init.mp4\"")
                rewrittenLines[initMapLineIndex] = modifiedLine
            }
        }
        for (segIdx, lineIdx) in segmentLines.enumerated() {
            rewrittenLines[lineIdx] = "segment_\(segIdx).ts"
        }
        let rewrittenContent = rewrittenLines.joined(separator: "\n")
        try? rewrittenContent.write(to: taskDir.appendingPathComponent(item.localPlayableFileName), atomically: true, encoding: .utf8)
        
        let manifest = DownloadManifest(itemId: itemId, segmentUrls: segmentUrls, headers: headers, keyUrl: keyUrl, localDirectory: item.localDirectory)
        activeManifests[itemId] = manifest
        let manifestUrl = taskDir.appendingPathComponent("manifest.json")
        if let md = try? JSONEncoder().encode(manifest) {
            try? md.write(to: manifestUrl)
        }
        
        await enqueueNextBatch(for: itemId)
    }
    
    private func enqueueNextBatch(for itemId: String) async {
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
        let totalSegments = manifest.segmentUrls.count
        
        let downloadedSet: Set<Int>
        if let cached = downloadedSegmentsCache[itemId] {
            downloadedSet = cached
        } else {
            let initialSet = await Task.detached(priority: .background) { () -> Set<Int> in
                var set = Set<Int>()
                let fm = FileManager.default
                for i in 0..<totalSegments {
                    let fileUrl = taskDir.appendingPathComponent("segment_\(i).ts")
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
            $0.status = (downloadedCount == totalSegments && totalSegments > 0) ? .completed : .downloading
        }
        
        if downloadedCount == totalSegments && totalSegments > 0 {
            activeManifests.removeValue(forKey: itemId)
            await finalizeAndAssembleMP4(for: itemId)
            return
        }
        
        let activeBgTasks = await session.tasks.2
        let runningForThisItem = activeBgTasks.compactMap { task -> Int? in
            guard let desc = task.taskDescription, desc.starts(with: "\(itemId)|") else { return nil }
            let comps = desc.split(separator: "|")
            if comps.count >= 2, let idx = Int(comps[1]) { return idx }
            return nil
        }
        
        let neededSlots = max(0, concurrencyLimit - runningForThisItem.count)
        if neededSlots > 0 {
            let indicesToStart = missingIndices.filter { !runningForThisItem.contains($0) }.prefix(neededSlots)
            for idx in indicesToStart {
                let url = manifest.segmentUrls[idx]
                var request = URLRequest(url: url)
                for (k, v) in manifest.headers { request.setValue(v, forHTTPHeaderField: k) }
                if request.value(forHTTPHeaderField: "User-Agent") == nil {
                    request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
                }
                
                let task = session.downloadTask(with: request)
                task.taskDescription = "\(itemId)|\(idx)|0|\(manifest.localDirectory)"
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
    }
    
    private nonisolated func extractTaskInfo(desc: String) -> TaskInfo? {
        let parts = desc.split(separator: "|")
        if parts.count >= 4 {
            let itemId = String(parts[0])
            let isDirect = parts[1] == "direct"
            let idx = isDirect ? 0 : (Int(parts[1]) ?? 0)
            let retries = Int(parts[2]) ?? 0
            let localDirectory = String(parts[3])
            return TaskInfo(itemId: itemId, isDirect: isDirect, index: idx, retries: retries, localDirectory: localDirectory)
        }
        return nil
    }
    
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let desc = downloadTask.taskDescription, let comps = extractTaskInfo(desc: desc) else { return }
        
        // Validate HTTP response code
        if let httpResponse = downloadTask.response as? HTTPURLResponse {
            guard (200...299).contains(httpResponse.statusCode) else {
                AppDiagnostics.shared.log("[DownloadManager] HTTP \(httpResponse.statusCode) on \(comps.isDirect ? "direct" : "seg \(comps.index)") for \(comps.itemId)")
                Task { @MainActor in
                    await self.handleSegmentFailure(comps: comps, statusCode: httpResponse.statusCode)
                }
                return
            }
        }
        
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int64) ?? 0
        guard fileSize > 0 else {
            AppDiagnostics.shared.log("[DownloadManager] Zero-byte download on \(comps.itemId)")
            Task { @MainActor in
                await self.handleSegmentFailure(comps: comps, statusCode: 0)
            }
            return
        }
        
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let taskDir = docs.appendingPathComponent(comps.localDirectory)
        try? FileManager.default.createDirectory(at: taskDir, withIntermediateDirectories: true)
        
        if comps.isDirect {
            let finalMp4 = taskDir.appendingPathComponent("video.mp4")
            try? FileManager.default.removeItem(at: finalMp4)
            try? FileManager.default.moveItem(at: location, to: finalMp4)
            Task { @MainActor in
                self.updateItem(id: comps.itemId) {
                    $0.localPlayableFileName = "video.mp4"
                    $0.downloadedBytes = fileSize
                    $0.totalBytes = fileSize
                    $0.progress = 1.0
                    $0.status = .completed
                }
                if let item = self.downloads.first(where: { $0.id == comps.itemId }) {
                    ToastManager.shared.show(
                        title: "Загрузка завершена",
                        subtitle: "«\(item.title)» сохранено",
                        icon: "checkmark.circle.fill"
                    )
                }
            }
            return
        }
        
        let finalUrl = taskDir.appendingPathComponent("segment_\(comps.index).ts")
        try? FileManager.default.removeItem(at: finalUrl)
        try? FileManager.default.moveItem(at: location, to: finalUrl)
        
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
            if self.downloadedSegmentsCache[comps.itemId] != nil {
                self.downloadedSegmentsCache[comps.itemId]?.insert(comps.index)
            }
            // If nil (e.g., background relaunch), leave nil so `enqueueNextBatch` scans disk accurately instead of overwriting with a 1-item set.
            await self.enqueueNextBatch(for: comps.itemId)
        }
    }
    
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let desc = task.taskDescription, let comps = extractTaskInfo(desc: desc) else { return }
        
        if let error = error as NSError?, error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled {
            return
        }
        
        guard let error else { return }
        
        Task { @MainActor in
            let statusCode = (task.response as? HTTPURLResponse)?.statusCode ?? (error as NSError).code
            await self.handleSegmentFailure(comps: comps, statusCode: statusCode)
        }
    }
    
    private func handleSegmentFailure(comps: TaskInfo, statusCode: Int) async {
        // If 401 or 403 (token expired): re-resolve the stream manifest
        if (statusCode == 401 || statusCode == 403) && comps.retries < 2 {
            AppDiagnostics.shared.log("[DownloadManager] Token expired for \(comps.itemId). Re-resolving stream...")
            if let item = downloads.first(where: { $0.id == comps.itemId }) {
                await prepareAndEnqueue(itemId: comps.itemId, item: item, preferredQuality: item.preferredQuality)
                return
            }
        }
        
        if comps.retries < 3 {
            if comps.isDirect {
                if let item = downloads.first(where: { $0.id == comps.itemId }) {
                    await prepareAndEnqueue(itemId: comps.itemId, item: item, preferredQuality: item.preferredQuality)
                }
                return
            }
            
            // Ленивое восстановление манифеста при пробуждении в фоне
            if self.activeManifests[comps.itemId] == nil {
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
                let manifestUrl = docs.appendingPathComponent(comps.localDirectory).appendingPathComponent("manifest.json")
                if let data = try? Data(contentsOf: manifestUrl),
                   let manifest = try? JSONDecoder().decode(DownloadManifest.self, from: data) {
                    self.activeManifests[comps.itemId] = manifest
                }
            }
            
            guard let manifest = self.activeManifests[comps.itemId],
                  manifest.segmentUrls.indices.contains(comps.index) else {
                await finishWithError(id: comps.itemId, message: "Не удалось восстановить список фрагментов загрузки")
                return
            }
            let url = manifest.segmentUrls[comps.index]
            var request = URLRequest(url: url)
            for (k, v) in manifest.headers { request.setValue(v, forHTTPHeaderField: k) }
            let newTask = self.session.downloadTask(with: request)
            newTask.taskDescription = "\(comps.itemId)|\(comps.index)|\(comps.retries + 1)|\(comps.localDirectory)"
            newTask.resume()
        } else {
            await finishWithError(id: comps.itemId, message: "Ошибка сети при загрузке (код \(statusCode))")
        }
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
        
        // Отменяем все активные таски URLSession для данного item
        session.getAllTasks { tasks in
            for task in tasks {
                if let desc = task.taskDescription, desc.hasPrefix(id + "|") {
                    task.cancel()
                }
            }
        }
        
        if let item = downloads.first(where: { $0.id == id }) {
            ToastManager.shared.show(
                title: "Ошибка",
                subtitle: "Не удалось скачать «\(item.title)»",
                icon: "exclamationmark.triangle.fill"
            )
        }
    }
    
    private func downloadDataDirectly(from url: URL, headers: [String: String]) async throws -> Data {
        var request = URLRequest(url: url)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await defaultSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }
    
    private func chooseMediaPlaylistUrl(from content: String, baseUrl: URL, preferredQuality: VideoQualityPreference) -> URL? {
        let lines = content.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        
        var variants: [(url: URL, height: Int, bandwidth: Double)] = []
        var currentBandwidth: Double = 0
        var currentHeight: Int = 0
        var isAv1 = false
        var hasStreamInf = false
        
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            
            if trimmed.hasPrefix("#EXT-X-STREAM-INF:") {
                hasStreamInf = true
                currentBandwidth = 0
                currentHeight = 0
                isAv1 = false
                
                let lower = trimmed.lowercased()
                
                // Parse CODECS and filter out AV1 streams
                if lower.contains("av01") || lower.contains("codecs=\"av01") || lower.contains("codecs=\"av1") || lower.contains("codecs='av1") {
                    isAv1 = true
                }
                
                // Parse BANDWIDTH or AVERAGE-BANDWIDTH
                if let bwRange = trimmed.range(of: #"BANDWIDTH=([0-9]+)"#, options: .regularExpression) {
                    let match = String(trimmed[bwRange])
                    let comps = match.components(separatedBy: "=")
                    if comps.count == 2, let bw = Double(comps[1]) {
                        currentBandwidth = bw
                    }
                } else if let avgBwRange = trimmed.range(of: #"AVERAGE-BANDWIDTH=([0-9]+)"#, options: .regularExpression) {
                    let match = String(trimmed[avgBwRange])
                    let comps = match.components(separatedBy: "=")
                    if comps.count == 2, let bw = Double(comps[1]) {
                        currentBandwidth = bw
                    }
                }
                
                // Parse RESOLUTION=WxH
                if let resRange = trimmed.range(of: #"RESOLUTION=([0-9]+)x([0-9]+)"#, options: .regularExpression) {
                    let match = String(trimmed[resRange]).replacingOccurrences(of: "RESOLUTION=", with: "")
                    let comps = match.components(separatedBy: "x")
                    if comps.count == 2, let h = Int(comps[1]) {
                        currentHeight = h
                    }
                }
            } else if hasStreamInf && !trimmed.hasPrefix("#") {
                hasStreamInf = false
                
                let lowerUrl = trimmed.lowercased()
                if lowerUrl.contains("av01") || lowerUrl.contains("_av1") || lowerUrl.contains(".av1") {
                    isAv1 = true
                }
                
                // If AV1 stream, filter out completely
                if isAv1 {
                    continue
                }
                
                // Fallback resolution detection from variant URL if not found in #EXT-X-STREAM-INF
                if currentHeight == 0 {
                    currentHeight = extractHeightFromUrlString(trimmed)
                }
                
                let variantUrl = trimmed.hasPrefix("http") ? URL(string: trimmed) : URL(string: trimmed, relativeTo: baseUrl)
                if let variantUrl = variantUrl?.absoluteURL {
                    variants.append((url: variantUrl, height: currentHeight, bandwidth: currentBandwidth))
                }
            }
        }
        
        if variants.isEmpty { return baseUrl }
        
        let targetHeight: Int
        switch preferredQuality {
        case .q1080: targetHeight = 1080
        case .q720: targetHeight = 720
        case .q480: targetHeight = 480
        case .q360: targetHeight = 360
        default: targetHeight = 1080
        }
        
        // Select the variant with highest resolution <= targetHeight, tie-breaking on highest bandwidth
        let eligible = variants.filter { $0.height > 0 && $0.height <= targetHeight }
        if !eligible.isEmpty {
            let sorted = eligible.sorted { a, b in
                if a.height != b.height {
                    return a.height > b.height
                }
                return a.bandwidth > b.bandwidth
            }
            return sorted.first?.url
        }
        
        // If no variant <= targetHeight exists, select the closest available resolution
        let sorted = variants.sorted { a, b in
            if a.height > 0 && b.height > 0 {
                let diffA = abs(a.height - targetHeight)
                let diffB = abs(b.height - targetHeight)
                if diffA != diffB {
                    return diffA < diffB
                }
            } else if a.height > 0 || b.height > 0 {
                return a.height > b.height
            }
            return a.bandwidth > b.bandwidth
        }
        return sorted.first?.url
    }
    
    private func extractHeightFromUrlString(_ urlString: String) -> Int {
        let pathWithoutQuery = urlString.components(separatedBy: "?").first?.lowercased() ?? urlString.lowercased()
        
        let pattern = #"(?:^|[/._\-])(2160|1440|1080|720|480|360|240)(?:p)?(?:\.m3u8|[/._\-]|$)"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
           let match = regex.firstMatch(in: pathWithoutQuery, options: [], range: NSRange(location: 0, length: pathWithoutQuery.utf16.count)),
           match.numberOfRanges >= 2,
           let range = Range(match.range(at: 1), in: pathWithoutQuery),
           let height = Int(pathWithoutQuery[range]) {
            return height
        }
        return 0
    }
    
    // MARK: - Export as MP4
    private func decryptHlsSegment(data: Data, key: Data, sequence: Int) -> Data? {
        guard key.count == 16 else { return nil }
        
        var iv = [UInt8](repeating: 0, count: 16)
        var seqBig = UInt64(sequence).bigEndian
        withUnsafeBytes(of: &seqBig) { bytes in
            for i in 0..<min(8, bytes.count) {
                iv[16 - bytes.count + i] = bytes[i]
            }
        }
        
        let bufferSize = data.count + kCCBlockSizeAES128
        var decryptedData = Data(count: bufferSize)
        var numBytesDecrypted: size_t = 0
        
        let cryptStatus = key.withUnsafeBytes { keyBytes in
            data.withUnsafeBytes { dataBytes in
                decryptedData.withUnsafeMutableBytes { decBytes in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyBytes.baseAddress, 16,
                        iv,
                        dataBytes.baseAddress, data.count,
                        decBytes.baseAddress, bufferSize,
                        &numBytesDecrypted
                    )
                }
            }
        }
        
        if cryptStatus == kCCSuccess {
            decryptedData.removeSubrange(numBytesDecrypted..<bufferSize)
            return decryptedData
        }
        return nil
    }

    private func isFmp4Data(_ data: Data) -> Bool {
        guard data.count >= 8 else { return false }
        let boxType = [UInt8](data[4..<8])
        let str = String(bytes: boxType, encoding: .ascii) ?? ""
        return str == "ftyp" || str == "moov" || str == "moof" || str == "styp"
    }

    private func remuxToCleanMp4(inputUrl: URL, outputUrl: URL, expectedDuration: Double? = nil) async throws {
        let asset = AVURLAsset(url: inputUrl)
        let fm = FileManager.default
        
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw NSError(domain: "ru.sloosh.export", code: 400, userInfo: [NSLocalizedDescriptionKey: "Видеодорожка не найдена"])
        }
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        
        let videoTimeRange = try await videoTrack.load(.timeRange)
        var targetDuration = videoTimeRange.duration
        
        if let expected = expectedDuration, expected > 0 {
            let expectedCM = CMTime(seconds: expected, preferredTimescale: 600)
            if !targetDuration.isNumeric || targetDuration.seconds > (expected * 1.1) || targetDuration.seconds < 1 {
                targetDuration = expectedCM
            }
        }
        
        let videoFormats = try await videoTrack.load(.formatDescriptions)
        let videoFormat = videoFormats.first
        
        let audioFormats = try? await audioTracks.first?.load(.formatDescriptions)
        let audioFormat = audioFormats?.first
        
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: outputUrl, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        videoInput.expectsMediaDataInRealTime = false
        
        guard reader.canAdd(videoOutput), writer.canAdd(videoInput) else {
            throw NSError(domain: "ru.sloosh.export", code: 401, userInfo: [NSLocalizedDescriptionKey: "Не удалось настроить видео"])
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
        
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "ru.sloosh.export", code: 402, userInfo: [NSLocalizedDescriptionKey: "Ошибка чтения видео"])
        }
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "ru.sloosh.export", code: 403, userInfo: [NSLocalizedDescriptionKey: "Ошибка записи MP4"])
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
                    lock.lock()
                    if isVideoFinished {
                        lock.unlock()
                        break
                    }
                    lock.unlock()
                    
                    if let sample = videoOutput.copyNextSampleBuffer() {
                        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                        lock.lock()
                        if !sessionStarted {
                            sessionStartPts = pts.isValid ? pts : .zero
                            writer.startSession(atSourceTime: sessionStartPts)
                            sessionStarted = true
                        }
                        let startPts = sessionStartPts
                        lock.unlock()
                        
                        let relPts = CMTimeSubtract(pts, startPts)
                        if !targetDuration.isNumeric || relPts <= targetDuration {
                            if !videoInput.append(sample) {
                                lock.lock()
                                if !isVideoFinished {
                                    isVideoFinished = true
                                    videoInput.markAsFinished()
                                    group.leave()
                                }
                                lock.unlock()
                                break
                            }
                        } else {
                            lock.lock()
                            if !isVideoFinished {
                                isVideoFinished = true
                                videoInput.markAsFinished()
                                group.leave()
                            }
                            lock.unlock()
                            break
                        }
                    } else {
                        lock.lock()
                        if !isVideoFinished {
                            isVideoFinished = true
                            videoInput.markAsFinished()
                            group.leave()
                        }
                        lock.unlock()
                        break
                    }
                }
            }
            
            if let aIn = audioInput, let aOut = audioOutput {
                group.enter()
                aIn.requestMediaDataWhenReady(on: queue) {
                    while aIn.isReadyForMoreMediaData {
                        lock.lock()
                        if isAudioFinished {
                            lock.unlock()
                            break
                        }
                        lock.unlock()
                        
                        if let sample = aOut.copyNextSampleBuffer() {
                            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                            lock.lock()
                            if !sessionStarted {
                                sessionStartPts = pts.isValid ? pts : .zero
                                writer.startSession(atSourceTime: sessionStartPts)
                                sessionStarted = true
                            }
                            let startPts = sessionStartPts
                            lock.unlock()
                            
                            let relPts = CMTimeSubtract(pts, startPts)
                            if !targetDuration.isNumeric || relPts <= targetDuration {
                                if !aIn.append(sample) {
                                    lock.lock()
                                    if !isAudioFinished {
                                        isAudioFinished = true
                                        aIn.markAsFinished()
                                        group.leave()
                                    }
                                    lock.unlock()
                                    break
                                }
                            } else {
                                lock.lock()
                                if !isAudioFinished {
                                    isAudioFinished = true
                                    aIn.markAsFinished()
                                    group.leave()
                                }
                                lock.unlock()
                                break
                            }
                        } else {
                            lock.lock()
                            if !isAudioFinished {
                                isAudioFinished = true
                                aIn.markAsFinished()
                                group.leave()
                            }
                            lock.unlock()
                            break
                        }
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
        
        // Fallback to AVAssetExportSession
        let presets = [
            AVAssetExportPresetPassthrough,
            AVAssetExportPresetHighestQuality,
            AVAssetExportPreset1920x1080
        ]
        
        for preset in presets {
            try? fm.removeItem(at: outputUrl)
            if let exportSession = AVAssetExportSession(asset: asset, presetName: preset) {
                exportSession.outputURL = outputUrl
                exportSession.outputFileType = .mp4
                exportSession.shouldOptimizeForNetworkUse = true
                if targetDuration.isNumeric && targetDuration.seconds > 0 {
                    exportSession.timeRange = CMTimeRange(start: .zero, duration: targetDuration)
                }
                await exportSession.export()
                let sessionSize = ((try? fm.attributesOfItem(atPath: outputUrl.path))?[.size] as? Int64) ?? 0
                if exportSession.status == .completed && fm.fileExists(atPath: outputUrl.path) && sessionSize > 1000 {
                    return
                }
            }
        }
        
        throw NSError(domain: "ru.sloosh.export", code: 404, userInfo: [NSLocalizedDescriptionKey: "Ошибка создания чистого MP4"])
    }

    func finalizeAndAssembleMP4(for itemId: String, silent: Bool = false) async {
        guard !assemblingItemIds.contains(itemId) else { return }
        assemblingItemIds.insert(itemId)
        defer { assemblingItemIds.remove(itemId) }
        
        guard let item = downloads.first(where: { $0.id == itemId }) else { return }
        let localDirectory = item.localDirectory
        let itemTitle = item.title

        enum AssemblyOutcome {
            case alreadyAssembled(Int64)
            case assembledMp4(Int64)
            case readyTs(Int64)
            case skipped
        }

        let outcome: AssemblyOutcome = await Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return .skipped }
            let taskDir = docs.appendingPathComponent(localDirectory)
            let finalMp4Url = taskDir.appendingPathComponent("video.mp4")

            if fm.fileExists(atPath: finalMp4Url.path),
               let size = (try? fm.attributesOfItem(atPath: finalMp4Url.path)[.size]) as? Int64,
               size > 1000 {
                return .alreadyAssembled(size)
            }

            let files = (try? fm.contentsOfDirectory(atPath: taskDir.path)) ?? []
            var segmentFiles: [String] = []
            let manifestUrl = taskDir.appendingPathComponent("manifest.json")
            if let mData = try? Data(contentsOf: manifestUrl),
               let manifest = try? JSONDecoder().decode(DownloadManifest.self, from: mData) {
                let totalCount = manifest.segmentUrls.count
                for i in 0..<totalCount {
                    let name = "segment_\(i).ts"
                    if fm.fileExists(atPath: taskDir.appendingPathComponent(name).path) {
                        segmentFiles.append(name)
                    }
                }
            }

            if segmentFiles.isEmpty {
                segmentFiles = files.filter { $0.hasPrefix("segment_") }
                    .sorted { a, b in
                        let numA = Int(a.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()) ?? 0
                        let numB = Int(b.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()) ?? 0
                        return numA < numB
                    }
            }

            guard !segmentFiles.isEmpty else { return .skipped }

            var totalSegmentBytes: Int64 = 0
            for segName in segmentFiles {
                if let attrs = try? fm.attributesOfItem(atPath: taskDir.appendingPathComponent(segName).path),
                   let s = attrs[.size] as? Int64 {
                    totalSegmentBytes += s
                }
            }

            let freeBytes: Int64 = {
                if let values = try? docs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
                   let avail = values.volumeAvailableCapacityForImportantUsage {
                    return avail
                }
                if let attrs = try? fm.attributesOfFileSystem(forPath: docs.path),
                   let free = attrs[.systemFreeSize] as? Int64 {
                    return free
                }
                return Int64.max
            }()

            if totalSegmentBytes > 0 && freeBytes < (totalSegmentBytes + 50_000_000) {
                AppDiagnostics.shared.log("finalizeAndAssembleMP4: Недостаточно места на устройстве (свободно ~\(freeBytes / 1_000_000) МБ, требуется ~\(totalSegmentBytes / 1_000_000) МБ). Сборка MP4 отложена.")
                return .skipped
            }

            func isFmp4Header(_ data: Data) -> Bool {
                guard data.count >= 8 else { return false }
                let marker = String(data: data.subdata(in: 4..<8), encoding: .ascii) ?? ""
                return marker == "ftyp" || marker == "styp" || marker == "moov" || marker == "moof"
            }

            let initFile = taskDir.appendingPathComponent("init.mp4")
            let initData = try? Data(contentsOf: initFile)
            let keyFile = taskDir.appendingPathComponent("key.bin")
            let keyData = try? Data(contentsOf: keyFile)
            let isFmp4Init = (initData != nil && isFmp4Header(initData!)) || (keyData != nil && (isFmp4Header(keyData!) || keyData!.count > 16))
            let firstSegData = (try? Data(contentsOf: taskDir.appendingPathComponent(segmentFiles[0]))) ?? Data()
            let isFmp4Segments = isFmp4Init || isFmp4Header(firstSegData)

            if isFmp4Segments {
                let tempStitchedUrl = fm.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
                fm.createFile(atPath: tempStitchedUrl.path, contents: nil)
                var writeSuccess = false
                if let fileHandle = try? FileHandle(forWritingTo: tempStitchedUrl) {
                    defer { try? fileHandle.close() }
                    do {
                        if let initData {
                            try fileHandle.write(contentsOf: initData)
                        } else if let keyData, isFmp4Header(keyData) {
                            try fileHandle.write(contentsOf: keyData)
                        }
                        for segName in segmentFiles {
                            let segUrl = taskDir.appendingPathComponent(segName)
                            if let segData = try? Data(contentsOf: segUrl) {
                                try fileHandle.write(contentsOf: segData)
                            }
                        }
                        writeSuccess = true
                    } catch {
                        AppDiagnostics.shared.log("finalizeAndAssembleMP4 fmp4 write error: \(error.localizedDescription)")
                    }
                }

                if writeSuccess {
                    try? fm.removeItem(at: finalMp4Url)
                    try? fm.moveItem(at: tempStitchedUrl, to: finalMp4Url)
                    let exactSize = ((try? fm.attributesOfItem(atPath: finalMp4Url.path))?[.size] as? Int64) ?? 0
                    if fm.fileExists(atPath: finalMp4Url.path) && exactSize > 1000 {
                        for segName in segmentFiles {
                            try? fm.removeItem(at: taskDir.appendingPathComponent(segName))
                        }
                        try? fm.removeItem(at: keyFile)
                        try? fm.removeItem(at: initFile)
                        try? fm.removeItem(at: taskDir.appendingPathComponent("local.m3u8"))
                        return .assembledMp4(exactSize)
                    }
                } else {
                    try? fm.removeItem(at: tempStitchedUrl)
                }
            }

            return .readyTs(totalSegmentBytes)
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
        case .readyTs(let totalSegmentBytes):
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
        case .skipped:
            break
        }
    }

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
        
        // 1. Direct copy if video.mp4 is already assembled (offloaded off MainActor)
        if fm.fileExists(atPath: finalMp4Url.path) {
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.copyItem(at: finalMp4Url, to: exportUrl)
            }.value
            return exportUrl
        }
        
        // 2. Direct copy if any other mp4 exists (offloaded off MainActor)
        let files = (try? fm.contentsOfDirectory(atPath: taskDir.path)) ?? []
        if let firstMp4 = files.first(where: { $0.hasSuffix(".mp4") }) {
            let srcUrl = taskDir.appendingPathComponent(firstMp4)
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.copyItem(at: srcUrl, to: exportUrl)
            }.value
            return exportUrl
        }
        
        // 3. Fallback via AVAssetExportSession on local.m3u8
        let m3u8Url = taskDir.appendingPathComponent("local.m3u8")
        if fm.fileExists(atPath: m3u8Url.path) {
            HlsProxyServer.shared.start(headers: [:], voices: [], subtitles: [], mediaId: "local")
            let relative = "\(item.localDirectory)/local.m3u8"
            if let encoded = relative.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
               let proxyUrl = URL(string: "http://127.0.0.1:8181/local/\(encoded)") {
                let asset = AVURLAsset(url: proxyUrl)
                let presets = [
                    AVAssetExportPresetHighestQuality,
                    AVAssetExportPreset1280x720,
                    AVAssetExportPresetPassthrough
                ]
                for preset in presets {
                    try? fm.removeItem(at: exportUrl)
                    if let session = AVAssetExportSession(asset: asset, presetName: preset) {
                        session.outputURL = exportUrl
                        session.outputFileType = .mp4
                        session.shouldOptimizeForNetworkUse = true
                        await session.export()
                        let size = ((try? fm.attributesOfItem(atPath: exportUrl.path))?[.size] as? Int64) ?? 0
                        if session.status == .completed && fm.fileExists(atPath: exportUrl.path) && size > 1000 {
                            return exportUrl
                        }
                    }
                }
            }
        }
        
        // 4. Fallback for legacy items: assemble into video.mp4 now
        await finalizeAndAssembleMP4(for: item.id, silent: true)
        if fm.fileExists(atPath: finalMp4Url.path) {
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.copyItem(at: finalMp4Url, to: exportUrl)
            }.value
            return exportUrl
        }
        
        throw NSError(domain: "ru.sloosh.export", code: 404, userInfo: [NSLocalizedDescriptionKey: "Файл видео не найден"])
    }

    func saveToPhotos(item: DownloadItem) async throws {
        let mp4Url = try await exportAsMP4(item: item)
        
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
