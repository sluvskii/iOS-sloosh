import Foundation
import AVKit

public struct ResolvedClipPlayback: Sendable {
    public let url: URL
    public let headers: [String: String]
    public let qualityUrls: [String: URL]

    let backupVoices: [String]?
    let preferredVoice: String?
    var edgeConfig: AllohaEdgeSessionConfig? = nil
    let lookupID = UUID()

    public init(url: URL, headers: [String: String], qualityUrls: [String: URL] = [:], backupVoices: [String]? = nil, preferredVoice: String? = nil) {
        self.backupVoices = backupVoices
        self.preferredVoice = preferredVoice
        self.url = url
        self.headers = headers
        self.qualityUrls = qualityUrls
    }
}

@MainActor
public final class ClipStreamResolver {
    public static let shared = ClipStreamResolver()

    private var cache: [String: (playback: ResolvedClipPlayback, expiresAt: Date)] = [:]
    private struct Lookup {
        let task: Task<ResolvedClipPlayback?, Never>
        var waiters: Set<UUID> = []
    }
    private var activeTasks: [String: Lookup] = [:]

    private init() {}

    public func invalidate(clipId: String) {
        let prefix = clipId + "_"
        cache = cache.filter { !$0.key.hasPrefix(prefix) }
        for key in Array(activeTasks.keys) where key.hasPrefix(prefix) {
            activeTasks.removeValue(forKey: key)?.task.cancel()
        }
    }

    public func clearCache() {
        cache.removeAll()
        activeTasks.values.forEach { $0.task.cancel() }
        activeTasks.removeAll()
    }

    static var source: MediaStreamSource {
        MediaStreamSource(rawValue: UserDefaults.standard.string(forKey: "preferredStreamSource") ?? "") ?? .source1
    }

    public func resolveClip(for clip: MovieClip) async -> ResolvedClipPlayback? {
        let preferred = Self.source
        if let result = await resolveClip(for: clip, source: preferred) { return result }
        guard preferred == .source2, !Task.isCancelled else { return nil }
        return await resolveClip(for: clip, source: .source1)
    }

    func resolveClip(for clip: MovieClip, source: MediaStreamSource, refresh: Bool = false) async -> ResolvedClipPlayback? {
        let key = "\(clip.id)_\(source.rawValue)"
        if refresh {
            cache.removeValue(forKey: key)
            activeTasks.removeValue(forKey: key)?.task.cancel()
        }
        if let cached = cache[key], cached.expiresAt > Date() { return cached.playback }
        guard !Task.isCancelled else { return nil }
        if let existing = activeTasks[key] { return await wait(for: existing.task, key: key) }

        let task = Task<ResolvedClipPlayback?, Never> { @MainActor in
            let result = await self.doResolve(clip: clip, source: source, refresh: refresh)
            // An invalidated task must never remove or overwrite its replacement.
            guard !Task.isCancelled else { return nil }
            self.activeTasks.removeValue(forKey: key)
            if let result {
                self.cache = self.cache.filter { $0.value.expiresAt > Date() }
                if self.cache.count >= 32, let oldest = self.cache.min(by: { $0.value.expiresAt < $1.value.expiresAt }) {
                    self.cache.removeValue(forKey: oldest.key)
                }
                // Do not keep a short-lived primary credential for ten minutes.
                let ttl: TimeInterval = source == .source1 ? 30 : 300
                self.cache[key] = (result, Date().addingTimeInterval(ttl))
            }
            return result
        }
        activeTasks[key] = Lookup(task: task)
        return await wait(for: task, key: key)
    }

    // Swipes, a winning alternate source and timeouts release just their own
    // interest. Downloads or a card taking over a prewarm can still share it.
    private func wait(for task: Task<ResolvedClipPlayback?, Never>, key: String) async -> ResolvedClipPlayback? {
        let id = UUID()
        activeTasks[key]?.waiters.insert(id)
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in
                // Let the visible card subscribe when a swipe cancels its own
                // prewarm in this same main-actor turn.
                try? await Task.sleep(for: .milliseconds(80))
                guard let self, self.activeTasks[key]?.waiters.remove(id) != nil,
                      self.activeTasks[key]?.waiters.isEmpty == true else { return }
                self.activeTasks.removeValue(forKey: key)?.task.cancel()
            }
        }
    }

    private func doResolve(clip: MovieClip, source: MediaStreamSource, refresh: Bool) async -> ResolvedClipPlayback? {
        AppDiagnostics.shared.log("[ClipStreamResolver] Resolving clip=\(clip.id) source=\(source.rawValue) kpId=\(clip.kpId ?? 0) tmdbId=\(clip.tmdbId ?? 0) title=\(clip.title)")

        let isClipTv = (clip.season != nil && (clip.season ?? 0) > 0) || (clip.episode != nil && (clip.episode ?? 0) > 0)

        // Branch 1: Source 2 (Collaps) when user manually selects Source 2
        if source == .source2 {
            let kpId = clip.kpId ?? 0
            if kpId > 0 || !clip.title.isEmpty {
                if let collaps = try? await CollapsRepository.shared.fetchMedia(kpId: kpId > 0 ? kpId : nil, title: clip.title, isTv: isClipTv) {
                    let res = collaps.apiResult
                    var streamUrlString: String? = nil
                    var matchedVoice: String? = nil
                    var voices: [String] = []

                    if let season = clip.season, let episode = clip.episode {
                        if let sObj = res.seasons.first(where: { $0.season == season }),
                           let epObj = sObj.episodes.first(where: { $0.episode == episode }) {
                            voices = epObj.translations.map(\.name)
                            if let trName = clip.translationName,
                               let tr = epObj.translations.first(where: { allohaTranslationNamesMatch($0.name, trName, exactOnly: true) })
                                    ?? epObj.translations.first(where: { allohaTranslationNamesMatch($0.name, trName, exactOnly: false) }) {
                                streamUrlString = tr.streamUrl
                                matchedVoice = tr.name
                            } else {
                                streamUrlString = epObj.translations.first?.streamUrl
                                matchedVoice = epObj.translations.first?.name
                            }
                        }
                    } else if let movie = res.movie {
                        voices = movie.translations.map(\.name)
                        if let trName = clip.translationName,
                           let tr = movie.translations.first(where: { allohaTranslationNamesMatch($0.name, trName, exactOnly: true) })
                                ?? movie.translations.first(where: { allohaTranslationNamesMatch($0.name, trName, exactOnly: false) }) {
                            streamUrlString = tr.streamUrl
                            matchedVoice = tr.name
                        } else {
                            streamUrlString = movie.translations.first?.streamUrl
                            matchedVoice = movie.translations.first?.name
                        }
                    }

                    if let streamUrlString, let url = URL(string: streamUrlString) {
                        AppDiagnostics.shared.log("[ClipStreamResolver] Resolved via Source 2 (Collaps) clip=\(clip.id) voice=\(matchedVoice ?? "default")")
                        return ResolvedClipPlayback(url: url, headers: CollapsRepository.streamHeaders,
                                                    backupVoices: voices, preferredVoice: matchedVoice)
                    }
                }
            }
            // Let the caller advance to the next source, without caching a
            // primary URL under the backup key.
            return nil
        }

        guard !Task.isCancelled else { return nil }
        // Branch 2: Source 1 (Alloha)
        // fetchByKpId checks its catalog cache before loading tokens on a miss.
        var targetIframe: String? = nil

        // 1. Query Alloha dynamic catalog using kpId, tmdbId or title
        let kpId = clip.kpId ?? 0
        if kpId > 0 || (clip.tmdbId != nil && clip.tmdbId! > 0) || !clip.title.isEmpty {
            if let res = try? await AllohaRepository.shared.fetchByKpId(kpId: kpId, tmdbId: clip.tmdbId, title: clip.title, isTv: isClipTv, forMoment: true) {
                if let season = clip.season, let episode = clip.episode {
                    if let sObj = res.seasons.first(where: { $0.season == season }),
                       let epObj = sObj.episodes.first(where: { $0.episode == episode }) {
                        if let trName = clip.translationName,
                           let tr = epObj.translations.first(where: { allohaTranslationNamesMatch($0.name, trName, exactOnly: true) })
                                ?? epObj.translations.first(where: { allohaTranslationNamesMatch($0.name, trName, exactOnly: false) }) {
                            targetIframe = tr.iframeUrl
                        } else {
                            targetIframe = epObj.translations.first?.iframeUrl
                        }
                    }
                } else if let movie = res.movie {
                    if let trName = clip.translationName,
                       let tr = movie.translations.first(where: { allohaTranslationNamesMatch($0.name, trName, exactOnly: true) })
                            ?? movie.translations.first(where: { allohaTranslationNamesMatch($0.name, trName, exactOnly: false) }) {
                        targetIframe = tr.iframeUrl
                    } else {
                        targetIframe = movie.translations.first?.iframeUrl ?? movie.iframeUrl
                    }
                }
            }
        }

        guard !Task.isCancelled else { return nil }
        // 2. Fallback to saved clip.iframeUrl if dynamic query didn't yield an iframe
        if (targetIframe == nil || targetIframe?.isEmpty == true),
           let savedIframe = clip.iframeUrl, !savedIframe.isEmpty {
            targetIframe = savedIframe
        }

        // 3. Resolve stream via AllohaRuntimeResolver
        if let iframe = targetIframe, !iframe.isEmpty {
            do {
                if refresh { AllohaRuntimeResolver.invalidateCache(for: iframe) }
                let resolver = AllohaRuntimeResolver()
                let resolved = try await resolver.resolve(iframeUrl: iframe)

                var resolvedUrlString = (resolved["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let audioVariants = (resolved["audioVariants"] as? [[String: Any]]) ?? []
                let allQualityVariants = (resolved["qualityVariants"] as? [[String: Any]]) ?? []
                var activeQualityVariants = allQualityVariants
                var audioID = audioVariants.first?["audioId"] as? String

                if let targetVoice = clip.translationName, !targetVoice.isEmpty {
                    let matchedVariant = findMatchingAudioVariant(in: audioVariants, for: targetVoice, isDedicatedIframe: true)
                    if let matchedVariant {
                        audioID = (matchedVariant["audioId"] as? String) ?? audioID
                        if let variantUrl = (matchedVariant["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !variantUrl.isEmpty {
                            resolvedUrlString = variantUrl
                        }
                        if let nestedQualities = matchedVariant["qualityVariants"] as? [[String: Any]], !nestedQualities.isEmpty {
                            activeQualityVariants = nestedQualities
                        }
                    }
                }

                // Строим карту доступных качеств, исключая AV1 кодеки
                var qualityMap: [String: URL] = [:]
                for variant in activeQualityVariants {
                    guard let rawLabel = variant["label"] as? String,
                          let rawUrl = variant["url"] as? String else { continue }
                    let label = normalizedQualityLabel(from: rawLabel)
                    let lowerLabel = label.lowercased()
                    let lowerUrl = rawUrl.lowercased()
                    if lowerLabel.contains("av1") || lowerLabel.contains("av01") || lowerUrl.contains("av1") || lowerUrl.contains("av01") {
                        continue
                    }
                    guard qualityHeight(label) <= 1080 else { continue }
                    if let url = URL(string: rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)) {
                        qualityMap[label] = url
                    }
                }

                // Cache the master separately from the user's current quality.
                // Auto must keep adaptive bitrate instead of pinning the largest rendition.
                let master = URL(string: resolvedUrlString)
                let chosenUrl: URL?
                if let master, master.host != nil, !resolvedUrlString.lowercased().contains("av01"),
                   !resolvedUrlString.lowercased().contains("av1") {
                    chosenUrl = master
                } else {
                    chosenUrl = qualityMap["720p"] ?? qualityMap["480p"] ?? qualityMap.values.first
                }

                if let chosenUrl {
                    var headers = (resolved["headers"] as? [String: String]) ?? [:]
                    if headers["Referer"] == nil && headers["referer"] == nil {
                        headers["Referer"] = "https://api.alloha.tv/"
                    }
                    AppDiagnostics.shared.log("[ClipStreamResolver] Successfully resolved clip=\(clip.id) quality=\(chosenUrl.lastPathComponent) host=\(chosenUrl.host ?? "") variants=\(qualityMap.keys)")
                    var playback = ResolvedClipPlayback(url: chosenUrl, headers: headers, qualityUrls: qualityMap,
                                                        preferredVoice: clip.translationName)
                    playback.edgeConfig = AllohaEdgeSessionConfig(dictionary: resolved["edgeSession"] as? [String: Any],
                                                                  headers: headers, resolution: nil, trackId: audioID)
                    return playback
                }
            } catch {
                AppDiagnostics.shared.log("[ClipStreamResolver] Stream resolution failed for clip \(clip.id): \(error)")
            }
        }


        guard !Task.isCancelled else { return nil }
        // 4. Last resort fallback: direct streamUrl (if present and not localhost proxy)
        if let directStr = clip.streamUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
           !directStr.isEmpty,
           let directUrl = URL(string: directStr) {
            let realUrl = extractRealUrl(from: directUrl)
            if let host = realUrl.host?.lowercased(), host != "127.0.0.1" && host != "localhost" {
                AppDiagnostics.shared.log("[ClipStreamResolver] Using direct streamUrl for clip=\(clip.id)")
                if ClipStreamPolicy.needsInspection(realUrl, backup: source == .source2) {
                    return ResolvedClipPlayback(url: realUrl, headers: CollapsRepository.streamHeaders,
                                                backupVoices: [], preferredVoice: clip.translationName)
                }
                return ResolvedClipPlayback(url: realUrl, headers: ["Referer": "https://api.alloha.tv/"])
            }
        }

        AppDiagnostics.shared.log("[ClipStreamResolver] Failed to resolve stream for clip=\(clip.id)")
        return nil
    }

    private func extractRealUrl(from url: URL) -> URL {
        guard let host = url.host?.lowercased(), (host == "127.0.0.1" || host == "localhost"),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItem = components.queryItems?.first(where: { $0.name == "url" }),
              let base64String = queryItem.value else {
            return url
        }
        var base64 = base64String
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 {
            base64.append("=")
        }
        guard let data = Data(base64Encoded: base64),
              let urlString = String(data: data, encoding: .utf8),
              let realUrl = URL(string: urlString) else {
            return url
        }
        return realUrl
    }

    private func normalizedQualityLabel(from rawLabel: String?) -> String {
        let label = (rawLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return "Поток" }
        if label.lowercased().hasSuffix("p") { return label }
        if Int(label) != nil { return "\(label)p" }
        return label
    }

    private func qualityHeight(_ label: String) -> Int {
        let clean = label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if clean == "4k" || clean == "2160p" || clean == "2160" { return 2160 }
        if clean == "2k" || clean == "1440p" || clean == "1440" { return 1440 }
        return Int(clean.replacingOccurrences(of: "p", with: "")) ?? 0
    }
}

/// Holds the isolated HLS listener for exactly as long as its consumer.
/// A failed inspection route must not fall through to the raw backup URL.
@MainActor
final class ClipStreamRoute {
    let url: URL
    let headers: [String: String]
    private var proxy: HlsProxyServer?

    init(_ info: ResolvedClipPlayback, quality: String, startTime: Double? = nil,
         cacheClip: MovieClip? = nil) async throws {
        let remote = info.qualityUrls[quality] ?? info.url
        guard let scheme = remote.scheme?.lowercased(), ["https", "http"].contains(scheme),
              remote.host != nil else { throw URLError(.badURL) }
        let route = ClipStreamPolicy.route(remote, backup: info.backupVoices != nil)
        if route != .direct {
            let (listener, local) = try await HlsProxyServer.clipProxy(
                for: remote, headers: info.headers, voices: info.backupVoices ?? [],
                preferredVoice: info.preferredVoice, inspectBackup: route == .inspectedBackup,
                startTime: startTime, edgeConfig: info.edgeConfig,
                cacheScope: cacheClip.map { clip in
                    [AuthRepository.shared.currentUser?.id ?? "guest", clip.id, String(clip.mediaId),
                     clip.translationName ?? "", quality, remote.absoluteString]
                }, lookupID: info.lookupID
            )
            if info.edgeConfig != nil && quality != "Авто" {
                listener.updateAllohaEdgePlaybackContext(resolution: quality)
            }
            proxy = listener
            url = local
            headers = [:]
        } else {
            url = remote
            headers = info.headers
        }
    }

    func updateTime(_ seconds: Double) {
        proxy?.updateAllohaEdgePlaybackContext(currentTime: seconds)
    }

    func close() {
        proxy?.finishClip()
        proxy = nil
    }
}
