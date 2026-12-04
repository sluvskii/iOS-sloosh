import Foundation
import SwiftData
import SwiftUI
import Combine

public struct PlaybackProgressRecord: Identifiable, Codable {
    public let mediaId: String
    public let kpId: Int
    public var tmdbId: Int?
    public let season: Int?
    public let episode: Int?
    public var voiceover: String?
    public var positionSec: Double
    public var durationSec: Double
    public var watched: Bool
    public var updatedAtMs: Int

    public var id: String { mediaId }

    public var isEpisode: Bool {
        season != nil && episode != nil
    }

    public var rootMediaKey: String {
        if let sRange = mediaId.range(of: "_s\\d+_e\\d+", options: .regularExpression) {
            return String(mediaId[..<sRange.lowerBound])
        }
        return mediaId
    }

    public var progressFraction: Double {
        guard durationSec.isFinite, durationSec > 0, positionSec.isFinite else { return 0 }
        return max(0, min(positionSec / durationSec, 0.999))
    }

    public init(
        mediaId: String,
        kpId: Int,
        tmdbId: Int? = nil,
        season: Int? = nil,
        episode: Int? = nil,
        voiceover: String? = nil,
        positionSec: Double = 0,
        durationSec: Double = 0,
        watched: Bool = false,
        updatedAtMs: Int = Int(Date().timeIntervalSince1970 * 1000)
    ) {
        self.mediaId = mediaId
        self.kpId = kpId
        self.tmdbId = tmdbId
        self.season = season
        self.episode = episode
        self.voiceover = voiceover
        self.positionSec = positionSec
        self.durationSec = durationSec
        self.watched = watched
        self.updatedAtMs = updatedAtMs
    }
}

public struct PlaybackMediaMetadata: Codable {
    public let kpId: Int
    public let tmdbId: Int?
    public let detailsId: String
    public let title: String
    public let type: String?
    public let posterUrl: String?
    public let backdropUrl: String?
    public let logoUrl: String?
    public let mediaKey: String?

    public init(
        kpId: Int,
        tmdbId: Int? = nil,
        detailsId: String,
        title: String,
        type: String? = nil,
        posterUrl: String? = nil,
        backdropUrl: String? = nil,
        logoUrl: String? = nil,
        mediaKey: String? = nil
    ) {
        self.kpId = kpId
        self.tmdbId = tmdbId
        self.detailsId = detailsId
        self.title = title
        self.type = type
        self.posterUrl = posterUrl
        self.backdropUrl = backdropUrl
        self.logoUrl = logoUrl
        self.mediaKey = mediaKey
    }
}

@MainActor
public final class PlaybackProgressStore: ObservableObject {
    public static let shared = PlaybackProgressStore()
    
    private var context: ModelContext { AppDatabase.shared.container.mainContext }
    private var cancellables = Set<AnyCancellable>()

    private static let episodeRegex = try! NSRegularExpression(pattern: "^(.+)_s(\\d+)_e(\\d+)$")
    private static let kpMovieRegex = try! NSRegularExpression(pattern: "^kp_(\\d+)$")
    private static let tmdbMovieRegex = try! NSRegularExpression(pattern: "^tmdb_(\\d+)$")

    public var currentUserId: String {
        guard let user = AuthRepository.shared.currentUser, !user.isAnonymous else {
            return "guest"
        }
        return user.id
    }

    private init() {
        AuthRepository.shared.$currentUser
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.handleUserChanged()
            }
            .store(in: &cancellables)
    }

    private var lastSyncedUserId: String?
    private var lastSyncTime: Date = .distantPast

    // MARK: - In-Memory High-Performance Caches
    private var recordMemoryCache: [String: PlaybackProgressRecord] = [:]
    private var recordModelCache: [String: ProgressRecordModel] = [:]
    private var isRecordCacheLoaded = false

    private var lastPlayedCache: [String: (season: Int?, episode: Int?)] = [:]
    private var isLastPlayedCacheLoaded = false

    private var lastVoiceoverCache: [String: String] = [:]
    private var isLastVoiceoverCacheLoaded = false

    private var metadataCache: [String: PlaybackMediaMetadata] = [:]
    private var isMetadataCacheLoaded = false

    private var tombstonesCache: [String: TimeInterval]? = nil
    private var cloudPushTask: Task<Void, Never>?

    public func invalidateMemoryCaches() {
        recordMemoryCache.removeAll()
        recordModelCache.removeAll()
        isRecordCacheLoaded = false
        lastPlayedCache.removeAll()
        isLastPlayedCacheLoaded = false
        lastVoiceoverCache.removeAll()
        isLastVoiceoverCacheLoaded = false
        metadataCache.removeAll()
        isMetadataCacheLoaded = false
        tombstonesCache = nil
    }

    private func ensureRecordCacheLoaded() {
        guard !isRecordCacheLoaded else { return }
        let activeUserId = currentUserId
        let descriptor = FetchDescriptor<ProgressRecordModel>(predicate: #Predicate { $0.userId == activeUserId })
        let models = (try? context.fetch(descriptor)) ?? []
        var cache: [String: PlaybackProgressRecord] = [:]
        var modelsByKey: [String: ProgressRecordModel] = [:]
        cache.reserveCapacity(models.count)
        modelsByKey.reserveCapacity(models.count)
        for model in models {
            modelsByKey[model.userMediaIdKey] = model
            cache[model.userMediaIdKey] = PlaybackProgressRecord(
                mediaId: model.mediaId,
                kpId: model.kpId,
                tmdbId: model.tmdbId,
                season: model.season,
                episode: model.episode,
                voiceover: model.voiceover,
                positionSec: model.positionSec,
                durationSec: model.durationSec,
                watched: model.watched,
                updatedAtMs: model.updatedAtMs
            )
        }
        recordMemoryCache = cache
        recordModelCache = modelsByKey
        isRecordCacheLoaded = true
    }

    public func handleUserChanged(force: Bool = false) {
        cloudPushTask?.cancel()
        cloudPushTask = nil
        lastCloudProgressPushDate = nil
        invalidateMemoryCaches()
        let user = AuthRepository.shared.currentUser
        if AuthRepository.shared.isAuthenticated, let user = user {
            let now = Date()
            if !force && lastSyncedUserId == user.id && now.timeIntervalSince(lastSyncTime) < 30.0 {
                return
            }
            lastSyncedUserId = user.id
            lastSyncTime = now
            
            Task {
                if let remoteProgress = await CloudSyncService.shared.fetchRemoteProgress(userId: user.id, idToken: user.idToken) {
                    await self.syncRemoteProgressToLocal(remoteProgress, userId: user.id)
                }
                if let remoteMetadata = await CloudSyncService.shared.fetchRemoteMetadata(userId: user.id, idToken: user.idToken) {
                    await self.syncRemoteMetadataToLocal(remoteMetadata, userId: user.id)
                }
            }
        } else {
            lastSyncedUserId = nil
        }
    }

    private func getRecordModel(mediaId: String) -> ProgressRecordModel? {
        ensureRecordCacheLoaded()
        let activeUserId = currentUserId
        let compositeKey = "\(activeUserId)_\(mediaId)"
        if let cached = recordModelCache[compositeKey] {
            return cached
        }
        let descriptor = FetchDescriptor<ProgressRecordModel>(predicate: #Predicate { $0.userMediaIdKey == compositeKey })
        if let fetched = try? context.fetch(descriptor).first {
            recordModelCache[compositeKey] = fetched
            return fetched
        }
        return nil
    }
    
    private func getRecord(mediaId: String) -> PlaybackProgressRecord? {
        ensureRecordCacheLoaded()
        let activeUserId = currentUserId
        let compositeKey = "\(activeUserId)_\(mediaId)"
        return recordMemoryCache[compositeKey]
    }

    private var lastDiskSaveDate: Date = .distantPast

    // MARK: - Persistent Tombstones (per-account isolated)
    private var tombstonesKey: String { "sloosh_deleted_progress_tombstones_v2_\(currentUserId)" }
    private let tombstoneRetentionSeconds: TimeInterval = 14 * 86400 // 14 days

    private func loadTombstones() -> [String: TimeInterval] {
        let now = Date().timeIntervalSince1970
        if let cached = tombstonesCache {
            if cached.values.contains(where: { now - $0 >= tombstoneRetentionSeconds }) {
                let valid = cached.filter { now - $0.value < tombstoneRetentionSeconds }
                tombstonesCache = valid
                UserDefaults.standard.set(valid, forKey: tombstonesKey)
                return valid
            }
            return cached
        }
        guard let dict = UserDefaults.standard.dictionary(forKey: tombstonesKey) as? [String: TimeInterval] else {
            tombstonesCache = [:]
            return [:]
        }
        let valid = dict.filter { now - $0.value < tombstoneRetentionSeconds }
        if valid.count != dict.count {
            UserDefaults.standard.set(valid, forKey: tombstonesKey)
        }
        tombstonesCache = valid
        return valid
    }

    private func addTombstones(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        var current = loadTombstones()
        let now = Date().timeIntervalSince1970
        for k in keys where !k.isEmpty {
            current[k] = now
        }
        tombstonesCache = current
        UserDefaults.standard.set(current, forKey: tombstonesKey)
    }

    public func isTombstoned(mediaId: String, rootKey: String? = nil, kpId: Int? = nil, tmdbId: Int? = nil) -> Bool {
        let tombstones = loadTombstones()
        if tombstones[mediaId] != nil { return true }
        if let root = rootKey, tombstones[root] != nil { return true }
        let rootNoSeason = mediaId.components(separatedBy: "_s")[0]
        if tombstones[rootNoSeason] != nil { return true }
        if let kp = kpId, kp > 0, tombstones["kp_\(kp)"] != nil { return true }
        if let tmdb = tmdbId, tmdb > 0 {
            if tombstones["tmdb_\(tmdb)"] != nil || tombstones["\(tmdb)"] != nil { return true }
        }
        return false
    }

    private func removeTombstone(mediaId: String, rootKey: String? = nil, kpId: Int? = nil, tmdbId: Int? = nil) {
        var current = loadTombstones()
        var changed = false
        if current.removeValue(forKey: mediaId) != nil { changed = true }
        let rootNoSeason = mediaId.components(separatedBy: "_s")[0]
        if current.removeValue(forKey: rootNoSeason) != nil { changed = true }
        if let root = rootKey, current.removeValue(forKey: root) != nil { changed = true }
        if let kp = kpId, kp > 0, current.removeValue(forKey: "kp_\(kp)") != nil { changed = true }
        if let tmdb = tmdbId, tmdb > 0 {
            if current.removeValue(forKey: "tmdb_\(tmdb)") != nil { changed = true }
            if current.removeValue(forKey: "\(tmdb)") != nil { changed = true }
        }
        if changed {
            tombstonesCache = current
            UserDefaults.standard.set(current, forKey: tombstonesKey)
        }
    }

    // MARK: - Watched Series Markers
    private func watchedSeriesKey(mediaKey: String, kpId: Int? = nil, tmdbId: Int? = nil) -> String {
        let activeUserId = currentUserId
        let canonical: String
        if let kp = kpId, kp > 0 {
            canonical = "kp_\(kp)"
        } else if let tmdb = tmdbId, tmdb > 0 {
            canonical = "tmdb_\(tmdb)"
        } else {
            canonical = mediaKey.components(separatedBy: "_s")[0]
        }
        return "sloosh_watched_series_\(activeUserId)_\(canonical)"
    }

    public func markSeriesWatched(mediaKey: String, kpId: Int? = nil, tmdbId: Int? = nil) {
        let key = watchedSeriesKey(mediaKey: mediaKey, kpId: kpId, tmdbId: tmdbId)
        UserDefaults.standard.set(true, forKey: key)
        if let kp = kpId, kp > 0 {
            UserDefaults.standard.set(true, forKey: watchedSeriesKey(mediaKey: "kp_\(kp)", kpId: kp, tmdbId: nil))
        }
        if let tmdb = tmdbId, tmdb > 0 {
            UserDefaults.standard.set(true, forKey: watchedSeriesKey(mediaKey: "tmdb_\(tmdb)", kpId: nil, tmdbId: tmdb))
        }

        ensureRecordCacheLoaded()
        let root = mediaKey.components(separatedBy: "_s")[0]
        for (k, mutRec) in recordMemoryCache {
            let recRoot = mutRec.rootMediaKey
            let matches = recRoot == root ||
                          (kpId != nil && kpId! > 0 && mutRec.kpId == kpId!) ||
                          (tmdbId != nil && tmdbId! > 0 && mutRec.tmdbId == tmdbId!)
            if matches {
                var rec = mutRec
                rec.watched = true
                recordMemoryCache[k] = rec
                if let model = getRecordModel(mediaId: rec.mediaId) {
                    model.watched = true
                }
            }
        }
        try? context.save()
        scheduleCloudProgressPush(force: true)
    }

    public func isSeriesMarkedWatched(mediaKey: String, kpId: Int? = nil, tmdbId: Int? = nil) -> Bool {
        let key = watchedSeriesKey(mediaKey: mediaKey, kpId: kpId, tmdbId: tmdbId)
        if UserDefaults.standard.bool(forKey: key) { return true }
        if let kp = kpId, kp > 0 {
            let altKey = watchedSeriesKey(mediaKey: "kp_\(kp)", kpId: kp, tmdbId: nil)
            if UserDefaults.standard.bool(forKey: altKey) { return true }
        }
        if let tmdb = tmdbId, tmdb > 0 {
            let altKey = watchedSeriesKey(mediaKey: "tmdb_\(tmdb)", kpId: nil, tmdbId: tmdb)
            if UserDefaults.standard.bool(forKey: altKey) { return true }
        }
        return false
    }

    public func unmarkSeriesWatched(mediaKey: String, kpId: Int? = nil, tmdbId: Int? = nil) {
        let key = watchedSeriesKey(mediaKey: mediaKey, kpId: kpId, tmdbId: tmdbId)
        UserDefaults.standard.removeObject(forKey: key)
        if let kp = kpId, kp > 0 {
            let altKey = watchedSeriesKey(mediaKey: "kp_\(kp)", kpId: kp, tmdbId: nil)
            UserDefaults.standard.removeObject(forKey: altKey)
        }
        if let tmdb = tmdbId, tmdb > 0 {
            let altKey = watchedSeriesKey(mediaKey: "tmdb_\(tmdb)", kpId: nil, tmdbId: tmdb)
            UserDefaults.standard.removeObject(forKey: altKey)
        }
    }

    // MARK: - Stream Source Persistence
    func saveLastStreamSource(mediaKey: String, source: MediaStreamSource) {
        guard !mediaKey.isEmpty else { return }
        let activeUserId = currentUserId
        let root = mediaKey.components(separatedBy: "_s")[0]
        let key = "sloosh_last_source_\(activeUserId)_\(root)"
        UserDefaults.standard.set(source.rawValue, forKey: key)
    }

    func loadLastStreamSource(mediaKey: String) -> MediaStreamSource? {
        guard !mediaKey.isEmpty else { return nil }
        let activeUserId = currentUserId
        let root = mediaKey.components(separatedBy: "_s")[0]
        let key = "sloosh_last_source_\(activeUserId)_\(root)"
        if let raw = UserDefaults.standard.string(forKey: key), let src = MediaStreamSource(rawValue: raw) {
            return src
        }
        return nil
    }

    private func mutateRecord(
        mediaId: String,
        kpId: Int? = nil,
        tmdbId: Int? = nil,
        season: Int? = nil,
        episode: Int? = nil,
        forceDiskSave: Bool = false,
        mutate: @escaping (inout PlaybackProgressRecord) -> Void
    ) {
        let activeUserId = currentUserId
        let compositeKey = "\(activeUserId)_\(mediaId)"
        var record = getRecord(mediaId: mediaId) ?? createDefaultRecord(mediaId: mediaId)

        // Enrich IDs from parameters
        if let kp = kpId, kp > 0 && record.kpId == 0 {
            record = PlaybackProgressRecord(
                mediaId: record.mediaId,
                kpId: kp,
                tmdbId: record.tmdbId ?? tmdbId,
                season: record.season ?? season,
                episode: record.episode ?? episode,
                voiceover: record.voiceover,
                positionSec: record.positionSec,
                durationSec: record.durationSec,
                watched: record.watched,
                updatedAtMs: record.updatedAtMs
            )
        }
        if let tmdb = tmdbId, tmdb > 0 && record.tmdbId == nil {
            record.tmdbId = tmdb
        }

        // Enrich IDs from metadata
        if record.kpId == 0 || record.tmdbId == nil {
            let root = record.rootMediaKey
            if let meta = loadMetadata(mediaKey: root) ?? (record.kpId > 0 ? loadMetadata(kpId: record.kpId) : nil) {
                if record.kpId == 0 && meta.kpId > 0 {
                    record = PlaybackProgressRecord(
                        mediaId: record.mediaId,
                        kpId: meta.kpId,
                        tmdbId: record.tmdbId ?? meta.tmdbId,
                        season: record.season ?? season,
                        episode: record.episode ?? episode,
                        voiceover: record.voiceover,
                        positionSec: record.positionSec,
                        durationSec: record.durationSec,
                        watched: record.watched,
                        updatedAtMs: record.updatedAtMs
                    )
                } else if record.tmdbId == nil, let t = meta.tmdbId, t > 0 {
                    record.tmdbId = t
                }
            }
        }

        // Active watching clears any accidental deletion tombstone
        removeTombstone(mediaId: mediaId, rootKey: record.rootMediaKey, kpId: record.kpId, tmdbId: record.tmdbId)

        // If watching an episode, unmark series completed marker
        if record.isEpisode {
            unmarkSeriesWatched(mediaKey: record.rootMediaKey, kpId: record.kpId, tmdbId: record.tmdbId)
        }

        mutate(&record)
        record.updatedAtMs = Int(Date().timeIntervalSince1970 * 1000)
        
        // Instant in-memory cache update
        recordMemoryCache[compositeKey] = record
        
        if let model = getRecordModel(mediaId: mediaId) {
            model.positionSec = record.positionSec
            model.durationSec = record.durationSec
            model.watched = record.watched
            model.updatedAtMs = record.updatedAtMs
            if record.kpId > 0 { model.kpId = record.kpId }
            if let v = record.voiceover { model.voiceover = v }
            if let t = record.tmdbId { model.tmdbId = t }
            if let s = record.season { model.season = s }
            if let e = record.episode { model.episode = e }
        } else {
            let newModel = ProgressRecordModel(
                userId: activeUserId,
                mediaId: record.mediaId,
                kpId: record.kpId,
                tmdbId: record.tmdbId,
                season: record.season,
                episode: record.episode,
                voiceover: record.voiceover,
                positionSec: record.positionSec,
                durationSec: record.durationSec,
                watched: record.watched,
                updatedAtMs: record.updatedAtMs
            )
            context.insert(newModel)
            recordModelCache[compositeKey] = newModel
        }

        let now = Date()
        if forceDiskSave || now.timeIntervalSince(lastDiskSaveDate) >= 15.0 {
            lastDiskSaveDate = now
            try? context.save()
            // Never bypass the cloud push throttle just because local disk persistence was requested
            scheduleCloudProgressPush(force: false)
        }
    }

    private var lastCloudProgressPushDate: Date?

    public func scheduleCloudProgressPush(force: Bool = false) {
        guard AuthRepository.shared.isAuthenticated, let user = AuthRepository.shared.currentUser else { return }

        if force {
            cloudPushTask?.cancel()
            cloudPushTask = nil
            lastCloudProgressPushDate = Date()
            let allRecords = self.listProgressRecords()
            Task {
                await CloudSyncService.shared.pushRemoteProgress(allRecords, userId: user.id, idToken: user.idToken)
            }
            return
        }

        let now = Date()
        let minInterval: TimeInterval = 30.0
        if let lastPush = lastCloudProgressPushDate {
            let elapsed = now.timeIntervalSince(lastPush)
            if elapsed < minInterval {
                if cloudPushTask == nil {
                    let delay = max(2.0, minInterval - elapsed)
                    cloudPushTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(delay))
                        guard let self, !Task.isCancelled else { return }
                        self.cloudPushTask = nil
                        guard AuthRepository.shared.isAuthenticated, let activeUser = AuthRepository.shared.currentUser else { return }
                        self.lastCloudProgressPushDate = Date()
                        let allRecords = self.listProgressRecords()
                        await CloudSyncService.shared.pushRemoteProgress(allRecords, userId: activeUser.id, idToken: activeUser.idToken)
                    }
                }
                return
            }
        }

        cloudPushTask?.cancel()
        cloudPushTask = nil
        lastCloudProgressPushDate = now
        let allRecords = self.listProgressRecords()
        Task {
            await CloudSyncService.shared.pushRemoteProgress(allRecords, userId: user.id, idToken: user.idToken)
        }
    }
    
    private func createDefaultRecord(mediaId: String) -> PlaybackProgressRecord {
        let range = NSRange(mediaId.startIndex..., in: mediaId)
        var kpId = 0
        var tmdbId: Int? = nil
        var season: Int? = nil
        var episode: Int? = nil

        var rootStr = mediaId
        if let match = Self.episodeRegex.firstMatch(in: mediaId, range: range) {
            if let rootRange = Range(match.range(at: 1), in: mediaId),
               let seasonRange = Range(match.range(at: 2), in: mediaId),
               let episodeRange = Range(match.range(at: 3), in: mediaId) {
                rootStr = String(mediaId[rootRange])
                season = Int(mediaId[seasonRange])
                episode = Int(mediaId[episodeRange])
                if rootStr.hasPrefix("kp_") {
                    kpId = Int(rootStr.dropFirst(3)) ?? 0
                } else if rootStr.hasPrefix("tmdb_") {
                    tmdbId = Int(rootStr.dropFirst(5))
                } else if rootStr.hasPrefix("movie_") {
                    tmdbId = Int(rootStr.dropFirst(6))
                } else if rootStr.hasPrefix("tv_") {
                    tmdbId = Int(rootStr.dropFirst(3))
                } else if let intVal = Int(rootStr) {
                    tmdbId = intVal
                }
            }
        } else if let match = Self.kpMovieRegex.firstMatch(in: mediaId, range: range) {
            if let kpRange = Range(match.range(at: 1), in: mediaId) {
                kpId = Int(mediaId[kpRange]) ?? 0
            }
        } else if let match = Self.tmdbMovieRegex.firstMatch(in: mediaId, range: range) {
            if let tmdbRange = Range(match.range(at: 1), in: mediaId) {
                tmdbId = Int(mediaId[tmdbRange])
            }
        } else if mediaId.hasPrefix("movie_") {
            tmdbId = Int(mediaId.dropFirst(6))
        } else if mediaId.hasPrefix("tv_") {
            tmdbId = Int(mediaId.dropFirst(3))
        } else if let intVal = Int(mediaId) {
            tmdbId = intVal
        }

        if kpId == 0 || tmdbId == nil {
            if let meta = loadMetadata(mediaKey: rootStr) ?? (kpId > 0 ? loadMetadata(kpId: kpId) : nil) {
                if kpId == 0 && meta.kpId > 0 { kpId = meta.kpId }
                if tmdbId == nil && (meta.tmdbId ?? 0) > 0 { tmdbId = meta.tmdbId }
            }
        }

        return PlaybackProgressRecord(
            mediaId: mediaId,
            kpId: kpId,
            tmdbId: tmdbId,
            season: season,
            episode: episode,
            voiceover: nil,
            positionSec: 0,
            durationSec: 0,
            watched: false,
            updatedAtMs: Int(Date().timeIntervalSince1970 * 1000)
        )
    }

    public func save(
        mediaId: String,
        kpId: Int? = nil,
        tmdbId: Int? = nil,
        season: Int? = nil,
        episode: Int? = nil,
        positionSec: Double,
        durationSec: Double? = nil,
        voiceover: String? = nil,
        forceDiskSave: Bool = false
    ) {
        guard !mediaId.isEmpty, positionSec.isFinite, positionSec >= 0 else { return }
        mutateRecord(
            mediaId: mediaId,
            kpId: kpId,
            tmdbId: tmdbId,
            season: season,
            episode: episode,
            forceDiskSave: forceDiskSave
        ) { record in
            // Protect against zeroing out valid non-zero progress
            if positionSec > 1 || record.positionSec <= 1 {
                record.positionSec = positionSec
            }
            if let v = voiceover, !v.isEmpty {
                record.voiceover = v
            }
            if let dur = durationSec, dur >= 120, dur.isFinite {
                record.durationSec = dur
                if dur >= 180 && record.positionSec >= 120 && ((record.positionSec / dur >= 0.93) || (dur - record.positionSec <= 90)) {
                    record.watched = true
                } else if dur >= 180 && record.positionSec < dur * 0.90 && (dur - record.positionSec > 120) {
                    record.watched = false
                }
            }
        }
    }

    public func save(
        mediaId: String,
        positionSec: Double,
        durationSec: Double? = nil,
        voiceover: String? = nil,
        forceDiskSave: Bool = false
    ) {
        save(mediaId: mediaId, kpId: nil, tmdbId: nil, season: nil, episode: nil, positionSec: positionSec, durationSec: durationSec, voiceover: voiceover, forceDiskSave: forceDiskSave)
    }

    public func save(mediaId: String, positionSec: Double, durationSec: Double? = nil, forceDiskSave: Bool = false) {
        save(mediaId: mediaId, kpId: nil, tmdbId: nil, season: nil, episode: nil, positionSec: positionSec, durationSec: durationSec, voiceover: nil, forceDiskSave: forceDiskSave)
    }

    public func load(mediaId: String) -> Double {
        guard !mediaId.isEmpty else { return 0 }
        return getRecord(mediaId: mediaId)?.positionSec ?? 0
    }

    public func loadVoiceover(mediaId: String) -> String? {
        guard !mediaId.isEmpty else { return nil }
        return getRecord(mediaId: mediaId)?.voiceover
    }

    public func loadDuration(mediaId: String) -> Double {
        guard !mediaId.isEmpty else { return 0 }
        return getRecord(mediaId: mediaId)?.durationSec ?? 0
    }

    public func normalizedProgress(mediaId: String) -> Double? {
        guard !mediaId.isEmpty else { return nil }
        guard let record = getRecord(mediaId: mediaId) else { return nil }
        let duration = record.durationSec
        let position = record.positionSec
        guard position.isFinite, duration.isFinite, duration > 0 else { return nil }
        return max(0, min(position / duration, 0.999))
    }

    public func loadWatched(mediaId: String) -> Bool {
        guard !mediaId.isEmpty else { return false }
        return getRecord(mediaId: mediaId)?.watched ?? false
    }

    public func markAsWatched(mediaId: String) {
        guard !mediaId.isEmpty else { return }
        mutateRecord(mediaId: mediaId, forceDiskSave: true) { record in
            record.watched = true
        }
    }

    public func setWatched(mediaId: String, watched: Bool) {
        guard !mediaId.isEmpty else { return }
        mutateRecord(mediaId: mediaId, forceDiskSave: true) { record in
            record.watched = watched
        }
    }

    public func loadUpdatedAtMs(mediaId: String) -> Int {
        guard !mediaId.isEmpty else { return 0 }
        return getRecord(mediaId: mediaId)?.updatedAtMs ?? 0
    }

    public func pushLocalProgressToCloud() async {
        guard AuthRepository.shared.isAuthenticated, let user = AuthRepository.shared.currentUser else { return }
        let allRecords = self.listProgressRecords()
        await CloudSyncService.shared.pushRemoteProgress(allRecords, userId: user.id, idToken: user.idToken)
    }

    public func removeRecord(mediaId: String) {
        guard !mediaId.isEmpty else { return }
        ensureRecordCacheLoaded()
        let activeUserId = currentUserId
        let compositeKey = "\(activeUserId)_\(mediaId)"
        recordMemoryCache.removeValue(forKey: compositeKey)
        let root = mediaId.components(separatedBy: "_s")[0]
        addTombstones([mediaId, root])
        if let model = getRecordModel(mediaId: mediaId) {
            recordModelCache.removeValue(forKey: compositeKey)
            context.delete(model)
            try? context.save()
            scheduleCloudProgressPush(force: true)
        }
    }

    public func removeHistory(for rootKey: String, kpId: Int? = nil, tmdbId: Int? = nil) {
        guard !rootKey.isEmpty || (kpId ?? 0) > 0 || (tmdbId ?? 0) > 0 else { return }
        let activeUserId = currentUserId
        
        var keysToTombstone = Set<String>()
        if !rootKey.isEmpty {
            keysToTombstone.insert(rootKey)
            let rootNoSeason = rootKey.components(separatedBy: "_s")[0]
            keysToTombstone.insert(rootNoSeason)
        }
        if let kp = kpId, kp > 0 {
            keysToTombstone.insert("kp_\(kp)")
        }
        if let tmdb = tmdbId, tmdb > 0 {
            keysToTombstone.insert("tmdb_\(tmdb)")
            keysToTombstone.insert("\(tmdb)")
        }

        // Expand with metadata if available
        if let meta = loadMetadata(mediaKey: rootKey) ?? (kpId.flatMap { $0 > 0 ? loadMetadata(kpId: $0) : nil }) {
            if meta.kpId > 0 { keysToTombstone.insert("kp_\(meta.kpId)") }
            if let t = meta.tmdbId, t > 0 {
                keysToTombstone.insert("tmdb_\(t)")
                keysToTombstone.insert("\(t)")
            }
            if !meta.detailsId.isEmpty { keysToTombstone.insert(meta.detailsId) }
            if let mk = meta.mediaKey, !mk.isEmpty { keysToTombstone.insert(mk) }
        }

        // Add to persistent tombstones
        addTombstones(keysToTombstone)
        
        // Remove from memory cache
        ensureRecordCacheLoaded()
        for (key, rec) in recordMemoryCache {
            let recRoot = rec.rootMediaKey
            let matches = keysToTombstone.contains(recRoot) ||
                          keysToTombstone.contains(rec.mediaId) ||
                          (rec.kpId > 0 && keysToTombstone.contains("kp_\(rec.kpId)")) ||
                          (rec.tmdbId.map { keysToTombstone.contains("tmdb_\($0)") || keysToTombstone.contains("\($0)") } ?? false)
            if matches {
                recordMemoryCache.removeValue(forKey: key)
                keysToTombstone.insert(rec.mediaId)
                addTombstones([rec.mediaId])
            }
        }

        // Remove from SwiftData context
        let predicate = #Predicate<ProgressRecordModel> { $0.userId == activeUserId }
        let allModels = (try? context.fetch(FetchDescriptor<ProgressRecordModel>(predicate: predicate))) ?? []
        
        var didDelete = false
        for model in allModels {
            let modelRoot = (model.season != nil && model.episode != nil) ? model.mediaId.components(separatedBy: "_s")[0] : model.mediaId
            let matches = keysToTombstone.contains(modelRoot) ||
                          keysToTombstone.contains(model.mediaId) ||
                          (model.kpId > 0 && keysToTombstone.contains("kp_\(model.kpId)")) ||
                          (model.tmdbId.map { keysToTombstone.contains("tmdb_\($0)") || keysToTombstone.contains("\($0)") } ?? false)
            if matches {
                keysToTombstone.insert(model.mediaId)
                addTombstones([model.mediaId])
                recordModelCache.removeValue(forKey: model.userMediaIdKey)
                context.delete(model)
                didDelete = true
            }
        }

        // Clean up last played episode & voiceover models
        let lpDesc = FetchDescriptor<LastPlayedEpisodeModel>(predicate: #Predicate { $0.userId == activeUserId })
        if let lpModels = try? context.fetch(lpDesc) {
            for lp in lpModels {
                let matches = (lp.mediaKey.map { keysToTombstone.contains($0) } ?? false) ||
                              (lp.kpId > 0 && keysToTombstone.contains("kp_\(lp.kpId)"))
                if matches {
                    context.delete(lp)
                    didDelete = true
                }
            }
        }

        let voDesc = FetchDescriptor<LastPlayedVoiceoverModel>(predicate: #Predicate { $0.userId == activeUserId })
        if let voModels = try? context.fetch(voDesc) {
            for vo in voModels {
                if keysToTombstone.contains(where: { vo.key.contains($0) }) {
                    context.delete(vo)
                    didDelete = true
                }
            }
        }
        
        if didDelete {
            lastPlayedCache.removeAll()
            isLastPlayedCacheLoaded = false
            lastVoiceoverCache.removeAll()
            isLastVoiceoverCacheLoaded = false
            try? context.save()
            scheduleCloudProgressPush(force: true)
        }
    }

    public func removeHistory(for rootKey: String) {
        removeHistory(for: rootKey, kpId: nil, tmdbId: nil)
    }

    private func ensureMetadataCacheLoaded() {
        guard !isMetadataCacheLoaded else { return }
        let activeUserId = currentUserId
        let descriptor = FetchDescriptor<PlaybackMetadataModel>(predicate: #Predicate { $0.userId == activeUserId })
        let models = (try? context.fetch(descriptor)) ?? []
        var cache: [String: PlaybackMediaMetadata] = [:]
        for model in models {
            let meta = PlaybackMediaMetadata(
                kpId: model.kpId,
                tmdbId: model.tmdbId,
                detailsId: model.detailsId,
                title: model.title,
                type: model.type,
                posterUrl: model.posterUrl,
                backdropUrl: model.backdropUrl,
                logoUrl: model.logoUrl,
                mediaKey: model.mediaKey
            )
            cache[model.userKpIdKey] = meta
            if !model.detailsId.isEmpty {
                cache["\(activeUserId)_\(model.detailsId)"] = meta
            }
            if let mk = model.mediaKey, !mk.isEmpty {
                cache["\(activeUserId)_\(mk)"] = meta
            }
            if model.kpId > 0 {
                cache["\(activeUserId)_kp_\(model.kpId)"] = meta
            }
            if let tmdb = model.tmdbId, tmdb > 0 {
                cache["\(activeUserId)_tmdb_\(tmdb)"] = meta
                cache["\(activeUserId)_\(tmdb)"] = meta
            }
        }
        metadataCache = cache
        isMetadataCacheLoaded = true
    }

    public func saveMetadata(
        kpId: Int = 0,
        tmdbId: Int? = nil,
        detailsId: String,
        title: String,
        type: String?,
        posterUrl: String?,
        backdropUrl: String?,
        logoUrl: String?,
        mediaKey: String? = nil
    ) {
        guard !detailsId.isEmpty, !title.isEmpty else { return }
        let activeUserId = currentUserId
        let resolvedKey = mediaKey ?? (kpId > 0 ? "kp_\(kpId)" : (detailsId.isEmpty ? "tmdb_\(tmdbId ?? 0)" : detailsId))
        let compositeKey = "\(activeUserId)_\(resolvedKey)"

        let descriptor = FetchDescriptor<PlaybackMetadataModel>(predicate: #Predicate { $0.userKpIdKey == compositeKey })
        let existingModel: PlaybackMetadataModel? = (try? context.fetch(descriptor).first) ?? {
            let altDescriptor = FetchDescriptor<PlaybackMetadataModel>(
                predicate: #Predicate { $0.userId == activeUserId && $0.detailsId == resolvedKey }
            )
            return try? context.fetch(altDescriptor).first
        }()

        var finalPoster = (posterUrl?.isEmpty == false) ? posterUrl : nil
        var finalBackdrop = (backdropUrl?.isEmpty == false) ? backdropUrl : nil
        var finalLogo = (logoUrl?.isEmpty == false) ? logoUrl : nil

        if finalPoster == nil || finalBackdrop == nil || finalLogo == nil {
            if let fallback = (kpId > 0 ? self.loadMetadata(kpId: kpId) : nil) ?? self.loadMetadata(mediaKey: resolvedKey) {
                if finalPoster == nil { finalPoster = fallback.posterUrl }
                if finalBackdrop == nil { finalBackdrop = fallback.backdropUrl }
                if finalLogo == nil { finalLogo = fallback.logoUrl }
            }
        }

        let savedMeta = PlaybackMediaMetadata(
            kpId: kpId,
            tmdbId: tmdbId,
            detailsId: detailsId,
            title: title,
            type: type,
            posterUrl: finalPoster,
            backdropUrl: finalBackdrop,
            logoUrl: finalLogo,
            mediaKey: resolvedKey
        )

        ensureMetadataCacheLoaded()
        metadataCache[compositeKey] = savedMeta
        if !detailsId.isEmpty { metadataCache["\(activeUserId)_\(detailsId)"] = savedMeta }
        if !resolvedKey.isEmpty { metadataCache["\(activeUserId)_\(resolvedKey)"] = savedMeta }
        if kpId > 0 { metadataCache["\(activeUserId)_kp_\(kpId)"] = savedMeta }
        if let t = tmdbId, t > 0 {
            metadataCache["\(activeUserId)_tmdb_\(t)"] = savedMeta
            metadataCache["\(activeUserId)_\(t)"] = savedMeta
        }

        if let model = existingModel {
            model.detailsId = detailsId
            if (!title.isEmpty && title != "Без названия") || model.title.isEmpty || model.title == "Без названия" {
                model.title = title
            }
            if let type = type, !type.isEmpty {
                model.type = type
            }
            if kpId > 0 { model.kpId = kpId }
            if let t = tmdbId, t > 0 { model.tmdbId = t }
            if let p = finalPoster, !p.isEmpty { model.posterUrl = p }
            if let b = finalBackdrop, !b.isEmpty { model.backdropUrl = b }
            if let l = finalLogo, !l.isEmpty { model.logoUrl = l }
            model.mediaKey = resolvedKey
            model.userKpIdKey = compositeKey
        } else {
            let model = PlaybackMetadataModel(
                userId: activeUserId,
                kpId: kpId,
                tmdbId: tmdbId,
                detailsId: detailsId,
                title: title,
                type: type,
                posterUrl: finalPoster,
                backdropUrl: finalBackdrop,
                logoUrl: finalLogo,
                mediaKey: resolvedKey
            )
            context.insert(model)
        }
        try? context.save()

        if AuthRepository.shared.isAuthenticated, let user = AuthRepository.shared.currentUser {
            let allMetadata = self.listAllMetadata()
            Task {
                await CloudSyncService.shared.pushRemoteMetadata(allMetadata, userId: user.id, idToken: user.idToken)
            }
        }
    }

    public func saveMetadata(
        kpId: Int,
        detailsId: String,
        title: String,
        type: String?,
        posterUrl: String?,
        backdropUrl: String?,
        logoUrl: String?
    ) {
        saveMetadata(
            kpId: kpId,
            tmdbId: nil,
            detailsId: detailsId,
            title: title,
            type: type,
            posterUrl: posterUrl,
            backdropUrl: backdropUrl,
            logoUrl: logoUrl,
            mediaKey: kpId > 0 ? "kp_\(kpId)" : detailsId
        )
    }

    func saveMetadata(details: MediaDetailsDto) {
        let kpId = details.ids?.kp ?? details.externalIds?.kp ?? 0
        let tmdbId = details.externalIds?.tmdb ?? details.ids?.tmdb ?? Int(details.id ?? "")
        let detailsId = details.id ?? (kpId > 0 ? "kp_\(kpId)" : String(tmdbId ?? 0))
        let title = details.title ?? details.originalTitle ?? "Без названия"

        saveMetadata(
            kpId: kpId,
            tmdbId: tmdbId,
            detailsId: detailsId,
            title: title,
            type: details.type,
            posterUrl: details.displayPosterUrl,
            backdropUrl: details.displayBackdropUrl ?? details.displayPosterUrl,
            logoUrl: details.displayLogoUrl,
            mediaKey: kpId > 0 ? "kp_\(kpId)" : (details.id ?? "tmdb_\(tmdbId ?? 0)")
        )
    }

    public func loadMetadata(mediaKey: String) -> PlaybackMediaMetadata? {
        guard !mediaKey.isEmpty else { return nil }
        ensureMetadataCacheLoaded()
        let activeUserId = currentUserId
        let compositeKey = "\(activeUserId)_\(mediaKey)"
        if let hit = metadataCache[compositeKey] {
            return hit
        }
        if let altHit = metadataCache["\(activeUserId)_\(mediaKey)"] {
            return altHit
        }
        // Secondary lookups in memory cache
        if mediaKey.hasPrefix("kp_"), let kp = Int(mediaKey.dropFirst(3)) {
            if let hit = metadataCache["\(activeUserId)_kp_\(kp)"] { return hit }
        } else if mediaKey.hasPrefix("tmdb_"), let tmdb = Int(mediaKey.dropFirst(5)) {
            if let hit = metadataCache["\(activeUserId)_tmdb_\(tmdb)"] { return hit }
        } else if let intVal = Int(mediaKey) {
            if let hit = metadataCache["\(activeUserId)_kp_\(intVal)"] ?? metadataCache["\(activeUserId)_tmdb_\(intVal)"] ?? metadataCache["\(activeUserId)_\(intVal)"] {
                return hit
            }
        }
        return nil
    }

    public func loadMetadata(kpId: Int) -> PlaybackMediaMetadata? {
        guard kpId > 0 else { return nil }
        return loadMetadata(mediaKey: "kp_\(kpId)")
    }

    public func listAllMetadata() -> [PlaybackMediaMetadata] {
        ensureMetadataCacheLoaded()
        var seen = Set<String>()
        var result: [PlaybackMediaMetadata] = []
        for meta in metadataCache.values {
            let key = meta.mediaKey ?? (meta.kpId > 0 ? "kp_\(meta.kpId)" : meta.detailsId)
            if !key.isEmpty && !seen.contains(key) {
                seen.insert(key)
                result.append(meta)
            }
        }
        return result
    }

    public func listProgressRecords(kpId: Int? = nil, mediaKey: String? = nil) -> [PlaybackProgressRecord] {
        ensureRecordCacheLoaded()
        let allRecords = Array(recordMemoryCache.values)
        var results: [PlaybackProgressRecord] = []
        var seriesRootKeys = Set<String>()
        
        let sortedRecords = allRecords.sorted { $0.updatedAtMs > $1.updatedAtMs }
        
        // Episodes first
        for var rec in sortedRecords {
            if rec.isEpisode {
                let rootKey = rec.rootMediaKey
                if isTombstoned(mediaId: rec.mediaId, rootKey: rootKey, kpId: rec.kpId, tmdbId: rec.tmdbId) {
                    continue
                }
                if let filterKpId = kpId, rec.kpId != filterKpId { continue }
                if let filterKey = mediaKey, rootKey != filterKey { continue }
                
                // Auto-enrich IDs from metadata if missing
                if rec.kpId == 0 || rec.tmdbId == nil {
                    if let meta = loadMetadata(mediaKey: rootKey) ?? (rec.kpId > 0 ? loadMetadata(kpId: rec.kpId) : nil) {
                        if rec.kpId == 0 && meta.kpId > 0 {
                            rec = PlaybackProgressRecord(
                                mediaId: rec.mediaId,
                                kpId: meta.kpId,
                                tmdbId: rec.tmdbId ?? meta.tmdbId,
                                season: rec.season,
                                episode: rec.episode,
                                voiceover: rec.voiceover,
                                positionSec: rec.positionSec,
                                durationSec: rec.durationSec,
                                watched: rec.watched,
                                updatedAtMs: rec.updatedAtMs
                            )
                        } else if rec.tmdbId == nil, let t = meta.tmdbId, t > 0 {
                            rec.tmdbId = t
                        }
                    }
                }
                
                seriesRootKeys.insert(rootKey)
                results.append(rec)
            }
        }
        
        // Movies
        for var rec in sortedRecords {
            if !rec.isEpisode {
                let rootKey = rec.mediaId
                if isTombstoned(mediaId: rec.mediaId, rootKey: rootKey, kpId: rec.kpId, tmdbId: rec.tmdbId) {
                    continue
                }
                if let filterKpId = kpId, rec.kpId != filterKpId { continue }
                if let filterKey = mediaKey, rootKey != filterKey { continue }
                if seriesRootKeys.contains(rootKey) { continue }
                
                // Auto-enrich IDs from metadata if missing
                if rec.kpId == 0 || rec.tmdbId == nil {
                    if let meta = loadMetadata(mediaKey: rootKey) ?? (rec.kpId > 0 ? loadMetadata(kpId: rec.kpId) : nil) {
                        if rec.kpId == 0 && meta.kpId > 0 {
                            rec = PlaybackProgressRecord(
                                mediaId: rec.mediaId,
                                kpId: meta.kpId,
                                tmdbId: rec.tmdbId ?? meta.tmdbId,
                                season: rec.season,
                                episode: rec.episode,
                                voiceover: rec.voiceover,
                                positionSec: rec.positionSec,
                                durationSec: rec.durationSec,
                                watched: rec.watched,
                                updatedAtMs: rec.updatedAtMs
                            )
                        } else if rec.tmdbId == nil, let t = meta.tmdbId, t > 0 {
                            rec.tmdbId = t
                        }
                    }
                }
                
                results.append(rec)
            }
        }
        
        return results.sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    private func ensureLastVoiceoverCacheLoaded() {
        guard !isLastVoiceoverCacheLoaded else { return }
        let activeUserId = currentUserId
        let descriptor = FetchDescriptor<LastPlayedVoiceoverModel>(predicate: #Predicate { $0.userId == activeUserId })
        let models = (try? context.fetch(descriptor)) ?? []
        var cache: [String: String] = [:]
        for m in models {
            if !m.voiceover.isEmpty {
                cache[m.userSourceKey] = m.voiceover
            }
        }
        lastVoiceoverCache = cache
        isLastVoiceoverCacheLoaded = true
    }

    public func saveLastVoiceover(
        mediaKey: String,
        source: String = "alloha",
        voiceover: String?,
        recordAffinity: Bool = false
    ) {
        guard !mediaKey.isEmpty else { return }
        ensureLastVoiceoverCacheLoaded()
        let activeUserId = currentUserId
        let normalizedSource: String = {
            let s = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if s == "source2" { return "collaps" }
            if s == "source1" || s.isEmpty { return "alloha" }
            return s
        }()
        let key = "\(normalizedSource).lastVoiceover.\(mediaKey)"
        let compositeKey = "\(activeUserId)_\(key)"
        let crossKey = "preferred.lastVoiceover.\(mediaKey)"
        let crossCompositeKey = "\(activeUserId)_\(crossKey)"
        
        let trimmedVoice = voiceover?.trimmingCharacters(in: .whitespacesAndNewlines)
        let usableVoice = (trimmedVoice.map { !$0.isEmpty && !isPlaceholderAudioTrackName($0) } == true) ? trimmedVoice : nil

        if let v = usableVoice {
            lastVoiceoverCache[compositeKey] = v
            lastVoiceoverCache[crossCompositeKey] = v
        } else {
            lastVoiceoverCache.removeValue(forKey: compositeKey)
        }
        
        let descriptor = FetchDescriptor<LastPlayedVoiceoverModel>(predicate: #Predicate { $0.userSourceKey == compositeKey })
        let crossDescriptor = FetchDescriptor<LastPlayedVoiceoverModel>(predicate: #Predicate { $0.userSourceKey == crossCompositeKey })
        if let v = usableVoice {
            if let model = try? context.fetch(descriptor).first {
                model.voiceover = v
            } else {
                context.insert(LastPlayedVoiceoverModel(userId: activeUserId, key: key, source: normalizedSource, voiceover: v))
            }
            if let crossModel = try? context.fetch(crossDescriptor).first {
                crossModel.voiceover = v
            } else {
                context.insert(LastPlayedVoiceoverModel(userId: activeUserId, key: crossKey, source: "preferred", voiceover: v))
            }
            if !isOriginalOrEnglishTranslation(v) {
                UserDefaults.standard.set(v, forKey: "sloosh_last_voiceover_global")
                if normalizedSource == "alloha" {
                    UserDefaults.standard.set(v, forKey: "alloha_last_translation_name")
                } else if normalizedSource == "collaps" {
                    UserDefaults.standard.set(v, forKey: "collaps_last_translation_name")
                }
                if recordAffinity {
                    VoiceoverAffinityStore.recordSelection(v)
                }
            }

            // Keep existing ProgressRecordModel & memory cache in sync with latest selection
            ensureRecordCacheLoaded()
            for (rKey, var rec) in recordMemoryCache {
                let root = rec.mediaId.components(separatedBy: "_s")[0]
                if root == mediaKey || rec.mediaId == mediaKey {
                    rec.voiceover = v
                    recordMemoryCache[rKey] = rec
                }
            }

            let recDesc = FetchDescriptor<ProgressRecordModel>(predicate: #Predicate { $0.userId == activeUserId })
            if let records = try? context.fetch(recDesc) {
                for rec in records {
                    let root = rec.mediaId.components(separatedBy: "_s")[0]
                    if root == mediaKey || rec.mediaId == mediaKey {
                        rec.voiceover = v
                    }
                }
            }
        } else if voiceover == nil || trimmedVoice?.isEmpty == true {
            if let model = try? context.fetch(descriptor).first {
                context.delete(model)
            }
        }
        try? context.save()
    }

    public func loadLastVoiceover(mediaKey: String, source: String = "alloha") -> String? {
        guard !mediaKey.isEmpty else { return nil }
        ensureLastVoiceoverCacheLoaded()
        let activeUserId = currentUserId
        let normalizedSource: String = {
            let s = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if s == "source2" { return "collaps" }
            if s == "source1" || s.isEmpty { return "alloha" }
            return s
        }()
        let altSource = normalizedSource == "alloha" ? "collaps" : "alloha"

        let candidates = [
            "\(activeUserId)_\(normalizedSource).lastVoiceover.\(mediaKey)",
            "\(activeUserId)_preferred.lastVoiceover.\(mediaKey)",
            "\(activeUserId)_\(altSource).lastVoiceover.\(mediaKey)"
        ]
        for key in candidates {
            if let v = lastVoiceoverCache[key], !v.isEmpty, !isPlaceholderAudioTrackName(v) {
                return v
            }
        }
        let records = listProgressRecords(mediaKey: mediaKey)
        return records.first(where: {
            guard let v = $0.voiceover, !v.isEmpty else { return false }
            return !isPlaceholderAudioTrackName(v)
        })?.voiceover
    }

    public func saveLastVoiceover(
        kpId: Int,
        source: String = "alloha",
        voiceover: String?,
        recordAffinity: Bool = false
    ) {
        if kpId > 0 {
            saveLastVoiceover(mediaKey: "kp_\(kpId)", source: source, voiceover: voiceover, recordAffinity: recordAffinity)
        }
    }

    public func loadLastVoiceover(kpId: Int, source: String = "alloha") -> String? {
        guard kpId > 0 else { return nil }
        return loadLastVoiceover(mediaKey: "kp_\(kpId)", source: source)
    }

    private func ensureLastPlayedCacheLoaded() {
        guard !isLastPlayedCacheLoaded else { return }
        let activeUserId = currentUserId
        let descriptor = FetchDescriptor<LastPlayedEpisodeModel>(predicate: #Predicate { $0.userId == activeUserId })
        let models = (try? context.fetch(descriptor)) ?? []
        var cache: [String: (season: Int?, episode: Int?)] = [:]
        for m in models {
            cache[m.userKpIdKey] = (m.season, m.episode)
        }
        lastPlayedCache = cache
        isLastPlayedCacheLoaded = true
    }

    public func saveLastPlayed(mediaKey: String, season: Int?, episode: Int?) {
        guard !mediaKey.isEmpty else { return }
        ensureLastPlayedCacheLoaded()
        let activeUserId = currentUserId
        let compositeKey = "\(activeUserId)_\(mediaKey)"
        lastPlayedCache[compositeKey] = (season, episode)

        let descriptor = FetchDescriptor<LastPlayedEpisodeModel>(predicate: #Predicate { $0.userKpIdKey == compositeKey })
        if let model = try? context.fetch(descriptor).first {
            if let s = season { model.season = s }
            if let e = episode { model.episode = e }
        } else {
            context.insert(LastPlayedEpisodeModel(userId: activeUserId, kpId: 0, mediaKey: mediaKey, season: season, episode: episode))
        }
        try? context.save()
    }

    public func loadLastSeason(mediaKey: String) -> Int? {
        guard !mediaKey.isEmpty else { return nil }
        ensureLastPlayedCacheLoaded()
        let activeUserId = currentUserId
        let compositeKey = "\(activeUserId)_\(mediaKey)"
        if let entry = lastPlayedCache[compositeKey], let s = entry.season, s > 0 {
            return s
        }
        let records = listProgressRecords(mediaKey: mediaKey)
        return records.first(where: { $0.season != nil })?.season
    }

    public func loadLastEpisode(mediaKey: String) -> Int? {
        guard !mediaKey.isEmpty else { return nil }
        ensureLastPlayedCacheLoaded()
        let activeUserId = currentUserId
        let compositeKey = "\(activeUserId)_\(mediaKey)"
        if let entry = lastPlayedCache[compositeKey], let e = entry.episode, e > 0 {
            return e
        }
        let records = listProgressRecords(mediaKey: mediaKey)
        return records.first(where: { $0.episode != nil })?.episode
    }

    public func saveLastPlayed(kpId: Int, season: Int?, episode: Int?) {
        if kpId > 0 {
            saveLastPlayed(mediaKey: "kp_\(kpId)", season: season, episode: episode)
        }
    }

    public func loadLastSeason(kpId: Int) -> Int? {
        guard kpId > 0 else { return nil }
        return loadLastSeason(mediaKey: "kp_\(kpId)")
    }

    public func loadLastEpisode(kpId: Int) -> Int? {
        guard kpId > 0 else { return nil }
        return loadLastEpisode(mediaKey: "kp_\(kpId)")
    }


    public func syncRemoteProgressToLocal(_ remoteRecords: [PlaybackProgressRecord], userId: String) async {
        guard !userId.isEmpty else { return }
        let predicate = #Predicate<ProgressRecordModel> { $0.userId == userId }
        let existing = (try? context.fetch(FetchDescriptor<ProgressRecordModel>(predicate: predicate))) ?? []
        var existingByMediaId: [String: ProgressRecordModel] = [:]
        for model in existing {
            existingByMediaId[model.mediaId] = model
        }

        let remoteMediaIds = Set(remoteRecords.map(\.mediaId))
        var hasLocalNewerOrOffline = false
        let lastSyncMs = Int((CloudSyncService.shared.lastSyncDate?.timeIntervalSince1970 ?? 0) * 1000)
        let oneDayAgoMs = Int((Date().timeIntervalSince1970 - 86400) * 1000)

        // 1. Проверяем локальные записи, которых нет в облаке
        for model in existing {
            let root = model.mediaId.components(separatedBy: "_s")[0]
            if isTombstoned(mediaId: model.mediaId, rootKey: root, kpId: model.kpId, tmdbId: model.tmdbId) {
                context.delete(model)
                hasLocalNewerOrOffline = true
            } else if !remoteMediaIds.contains(model.mediaId) {
                // Если запись обновлена офлайн (метка свежее последней синхронизации или за последние 24ч) — сохраняем!
                if model.updatedAtMs >= lastSyncMs || model.updatedAtMs >= oneDayAgoMs {
                    hasLocalNewerOrOffline = true
                } else {
                    // Старая запись, удалённая на другом устройстве
                    context.delete(model)
                }
            }
        }

        // 2. Вставляем или обновляем записи из облака
        for remote in remoteRecords {
            let root = remote.rootMediaKey
            if isTombstoned(mediaId: remote.mediaId, rootKey: root, kpId: remote.kpId, tmdbId: remote.tmdbId) {
                hasLocalNewerOrOffline = true
                continue
            }

            if let local = existingByMediaId[remote.mediaId] {
                if remote.updatedAtMs >= local.updatedAtMs {
                    local.positionSec = remote.positionSec
                    local.durationSec = remote.durationSec
                    local.watched = remote.watched
                    local.updatedAtMs = remote.updatedAtMs
                    if let v = remote.voiceover { local.voiceover = v }
                    if let t = remote.tmdbId { local.tmdbId = t }
                    if let s = remote.season { local.season = s }
                    if let e = remote.episode { local.episode = e }
                    if remote.kpId > 0 { local.kpId = remote.kpId }
                } else {
                    // Локальная запись новее облачной (смотрели офлайн)!
                    hasLocalNewerOrOffline = true
                }
            } else {
                let model = ProgressRecordModel(
                    userId: userId,
                    mediaId: remote.mediaId,
                    kpId: remote.kpId,
                    tmdbId: remote.tmdbId,
                    season: remote.season,
                    episode: remote.episode,
                    voiceover: remote.voiceover,
                    positionSec: remote.positionSec,
                    durationSec: remote.durationSec,
                    watched: remote.watched,
                    updatedAtMs: remote.updatedAtMs
                )
                context.insert(model)
            }

            // Синхронизируем последний просмотренный эпизод и озвучку для сериалов
            if remote.isEpisode, let season = remote.season, let episode = remote.episode {
                let root = remote.rootMediaKey
                let lastPlayedKey = "\(userId)_\(root)"
                let lastPlayedDesc = FetchDescriptor<LastPlayedEpisodeModel>(predicate: #Predicate { $0.userKpIdKey == lastPlayedKey })
                if let lpModel = try? context.fetch(lastPlayedDesc).first {
                    lpModel.season = season
                    lpModel.episode = episode
                } else {
                    context.insert(LastPlayedEpisodeModel(userId: userId, kpId: remote.kpId, mediaKey: root, season: season, episode: episode))
                }

                if let voiceover = remote.voiceover, !voiceover.isEmpty, !isPlaceholderAudioTrackName(voiceover) {
                    let voKey = "\(userId)_alloha.lastVoiceover.\(root)"
                    let voDesc = FetchDescriptor<LastPlayedVoiceoverModel>(predicate: #Predicate { $0.userSourceKey == voKey })
                    if let voModel = try? context.fetch(voDesc).first {
                        voModel.voiceover = voiceover
                    } else {
                        context.insert(LastPlayedVoiceoverModel(userId: userId, key: "alloha.lastVoiceover.\(root)", source: "alloha", voiceover: voiceover))
                    }
                    let crossKey = "\(userId)_preferred.lastVoiceover.\(root)"
                    let crossDesc = FetchDescriptor<LastPlayedVoiceoverModel>(predicate: #Predicate { $0.userSourceKey == crossKey })
                    if (try? context.fetch(crossDesc).first) == nil {
                        context.insert(LastPlayedVoiceoverModel(userId: userId, key: "preferred.lastVoiceover.\(root)", source: "preferred", voiceover: voiceover))
                    }
                }
            }
        }

        try? context.save()

        // Refresh in-memory caches from the newly synced database state
        self.recordModelCache.removeAll()
        self.isRecordCacheLoaded = false
        self.isLastPlayedCacheLoaded = false
        self.isLastVoiceoverCacheLoaded = false
        ensureRecordCacheLoaded()
        ensureLastPlayedCacheLoaded()
        ensureLastVoiceoverCacheLoaded()

        // 3. Smart Merge: если у нас были более свежие офлайн-просмотры, выгружаем объединённый результат в облако!
        if hasLocalNewerOrOffline, let user = AuthRepository.shared.currentUser, user.id == userId {
            let all = self.listProgressRecords()
            Task {
                await CloudSyncService.shared.pushRemoteProgress(all, userId: userId, idToken: user.idToken)
            }
        }
    }

    public func syncRemoteMetadataToLocal(_ remoteMetadata: [PlaybackMediaMetadata], userId: String) async {
        guard !userId.isEmpty else { return }
        let predicate = #Predicate<PlaybackMetadataModel> { $0.userId == userId }
        let existing = (try? context.fetch(FetchDescriptor<PlaybackMetadataModel>(predicate: predicate))) ?? []
        var existingByKey: [String: PlaybackMetadataModel] = [:]
        for model in existing {
            let key = (model.mediaKey?.isEmpty == false ? model.mediaKey : nil) ?? (model.kpId > 0 ? "kp_\(model.kpId)" : (model.detailsId.isEmpty ? "tmdb_\(model.tmdbId ?? 0)" : model.detailsId))
            if !key.isEmpty {
                existingByKey[key] = model
            }
        }

        for item in remoteMetadata {
            let key = (item.mediaKey?.isEmpty == false ? item.mediaKey : nil) ?? (item.kpId > 0 ? "kp_\(item.kpId)" : (item.detailsId.isEmpty ? "tmdb_\(item.tmdbId ?? 0)" : item.detailsId))
            guard !key.isEmpty else { continue }
            if let local = existingByKey[key] {
                local.title = item.title
                local.type = item.type
                local.posterUrl = item.posterUrl
                local.backdropUrl = item.backdropUrl
                local.logoUrl = item.logoUrl
                if let t = item.tmdbId { local.tmdbId = t }
            } else {
                let model = PlaybackMetadataModel(
                    userId: userId,
                    kpId: item.kpId,
                    tmdbId: item.tmdbId,
                    detailsId: item.detailsId,
                    title: item.title,
                    type: item.type,
                    posterUrl: item.posterUrl,
                    backdropUrl: item.backdropUrl,
                    logoUrl: item.logoUrl,
                    mediaKey: key
                )
                context.insert(model)
            }
        }

        try? context.save()

        // Refresh in-memory metadata cache from the newly synced database state
        self.isMetadataCacheLoaded = false
        ensureMetadataCacheLoaded()
    }
}
