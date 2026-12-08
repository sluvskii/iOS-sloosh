import SwiftUI
import UIKit
import AVKit
import Combine

// MARK: - In-Memory Session Progress Store for Clips (Current session only)

@MainActor
final class ClipSessionProgressStore {
    static let shared = ClipSessionProgressStore()
    private var positions: [String: Double] = [:]

    private init() {}

    func savePosition(_ seconds: Double, for clipId: String) {
        positions[clipId] = seconds
    }

    func getPosition(for clipId: String) -> Double? {
        return positions[clipId]
    }

    func clearPosition(for clipId: String) {
        positions.removeValue(forKey: clipId)
    }

    func clearAll() {
        positions.removeAll()
    }
}

// MARK: - Isolated Clip Progress Observer (Prevents full-feed re-renders during playback)

@MainActor
final class ClipProgressObserver: ObservableObject {
    @Published var progress: Double = 0.0
}

// MARK: - Dedicated Playback Coordinator for Feed

@MainActor
final class ClipPlaybackCoordinator: ObservableObject {
    @Published var activePlayer: AVPlayer?
    @Published var isVideoReady: Bool = false
    @Published var isResolving: Bool = false
    @Published var isPlaying: Bool = false
    let progressObserver = ClipProgressObserver()
    var clipProgress: Double {
        get { progressObserver.progress }
        set { progressObserver.progress = newValue }
    }
    @Published var isScrubbing: Bool = false
    @Published var isFastForwarding: Bool = false
    @Published var hasError: Bool = false
    @Published var availableQualities: [String] = ["Авто", "1080p", "720p", "480p", "360p"]
    @Published var currentQuality: String = UserDefaults.standard.string(forKey: "sloosh_moments_quality") ?? "Авто"
    @Published var playbackSpeed: Float = 1.0
    var onClipEnded: (() -> Void)?

    var speedLabel: String {
        if playbackSpeed == 1.0 {
            return "1.0x"
        } else if playbackSpeed == Float(Int(playbackSpeed)) {
            return "\(Int(playbackSpeed)).0x"
        } else {
            return String(format: "%.2gx", playbackSpeed)
        }
    }

    private var currentClipId: String?
    private var currentClip: MovieClip?
    private var currentQualityUrls: [String: URL] = [:]
    private var currentHeaders: [String: String] = [:]
    private var currentPlayingUrl: URL?
    private var timeObserver: Any?
    private var playerStatusObserver: NSKeyValueObservation?
    private var playerTimeStatusObserver: NSKeyValueObservation?
    private var resolvePlaybackTask: Task<Void, Never>?
    private var didPerformInitialSeek: Bool = false
    private var targetStartSec: Double = 0.0
    private var retryCount: Int = 0
    private(set) var wasUserPaused: Bool = false

    // Background Prewarming Task for Next Clips Stream Resolution
    private var prewarmTask: Task<Void, Never>?

    private var session = ClipPlaybackSession()
    private var canPlay: Bool {
        session.isEnabled && PlaybackFocus.shared.ownsMoment(self)
    }

    func setPlaybackEnabled(_ enabled: Bool) {
        if enabled {
            guard PlaybackFocus.shared.claimMoment(self) else { return }
            session.setEnabled(true)
        } else {
            session.setEnabled(false)
            cleanup()
            onClipEnded = nil
            PlaybackFocus.shared.releaseMoment(self)
        }
    }

    init() {
        let savedQuality = UserDefaults.standard.string(forKey: "sloosh_moments_quality") ?? "Авто"
        // Сохранённое когда-то качество выше 1080p сбрасываем — iPhone его не воспроизводит
        let savedHeight = Int(savedQuality.replacingOccurrences(of: "p", with: "")) ?? 0
        let resolvedQuality = (savedQuality != "Авто" && savedHeight > 1080) ? "Авто" : savedQuality
        self.currentQuality = resolvedQuality
        if resolvedQuality != savedQuality {
            UserDefaults.standard.set(resolvedQuality, forKey: "sloosh_moments_quality")
        }
    }

    func setupPlayer(for clip: MovieClip, allClips: [MovieClip] = [], isRetry: Bool = false, preserveUserPause: Bool = false) {

        guard canPlay else { return }
        cleanup()
        let generation = session.generation
        currentClip = clip
        currentClipId = clip.id
        isResolving = true
        isVideoReady = false
        hasError = false
        isScrubbing = false
        isFastForwarding = false
        didPerformInitialSeek = false
        if !isRetry {
            retryCount = 0
            if !preserveUserPause { wasUserPaused = false }
        }
        isPlaying = !wasUserPaused

        // Restore in-session playback position if user returned to this clip
        let savedSec = ClipSessionProgressStore.shared.getPosition(for: clip.id)
        if let savedSec, savedSec > (clip.startTime + 0.5), savedSec < (clip.endTime - 0.75) {
            targetStartSec = savedSec
            AppDiagnostics.shared.log("[ClipPlayback] Resuming clip=\(clip.id) from saved session time=\(savedSec)s (startTime was \(clip.startTime)s)")
        } else {
            targetStartSec = clip.startTime
        }

        // Initialize progressObserver immediately so the scrubber bar matches restored progress
        let clipDur = max(1.0, clip.endTime - clip.startTime)
        let elapsed = max(0.0, targetStartSec - clip.startTime)
        clipProgress = min(1.0, max(0.0, elapsed / clipDur))

        AppDiagnostics.shared.log("[ClipPlayback] setupPlayer clip=\(clip.id) title=\(clip.title) targetStartSec=\(targetStartSec)")

        resolvePlaybackTask = Task { [weak self] in
            guard let self else { return }
            let playbackInfo = await ClipStreamResolver.shared.resolveClip(for: clip)
            guard !Task.isCancelled, self.canPlay, self.session.accepts(generation) else { return }
            guard let playbackInfo else {
                self.isResolving = false
                self.hasError = true
                AppDiagnostics.shared.log("[ClipPlayback] Failed to resolve clip=\(clip.id)")
                return
            }
            guard !Task.isCancelled, self.currentClipId == clip.id else { return }
            self.currentQualityUrls = playbackInfo.qualityUrls
            self.currentHeaders = playbackInfo.headers
            self.currentPlayingUrl = playbackInfo.url

            // Обновляем доступные качества из полученных потоков
            if !playbackInfo.qualityUrls.isEmpty {
                let sortedKeys = playbackInfo.qualityUrls.keys.sorted {
                    let h1 = Int($0.replacingOccurrences(of: "p", with: "")) ?? 0
                    let h2 = Int($1.replacingOccurrences(of: "p", with: "")) ?? 0
                    return h1 > h2
                }
                // Качества выше 1080p с балансира приходят в кодеке, который iPhone
                // не воспроизводит — в меню их не показываем вовсе
                let cappedKeys = sortedKeys.filter { key in
                    (Int(key.replacingOccurrences(of: "p", with: "")) ?? 0) <= 1080
                }
                self.availableQualities = ["Авто"] + cappedKeys
            }

            let asset = AVURLAsset(url: playbackInfo.url, options: ["AVURLAssetHTTPHeaderFieldsKey": playbackInfo.headers])
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 10.0
            self.applyQuality(self.currentQuality, to: item)

            if playbackInfo.qualityUrls.isEmpty {
                Task { [weak self] in
                    await self?.fetchMasterPlaylistQualities(url: playbackInfo.url, headers: playbackInfo.headers)
                }
            }

            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)

            let player = AVPlayer(playerItem: item)
            player.actionAtItemEnd = .none
            player.automaticallyWaitsToMinimizeStalling = true
            self.activePlayer = player
            if !self.isPlaying {
                player.pause()
            }

            self.attachPlayerObservers(player: player, item: item, clip: clip)
            self.prewarmNext(after: clip, in: allClips)
        }
    }

    private func attachPlayerObservers(player: AVPlayer, item: AVPlayerItem?, clip: MovieClip) {
        guard let item else { return }
        let generation = session.generation
        playerStatusObserver?.invalidate()
        playerStatusObserver = item.observe(\.status, options: [.new, .initial]) { [weak self, weak player] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self, let player, self.isCurrent(player, item: observedItem, generation: generation) else { return }
                if observedItem.status == .readyToPlay {
                    self.isResolving = false
                    self.hasError = false
                    AppDiagnostics.shared.log("[ClipPlayback] readyToPlay clip=\(clip.id)")

                    if !self.didPerformInitialSeek {
                        self.didPerformInitialSeek = true
                        let seekSec = self.targetStartSec
                        if seekSec > 0.5 {
                            let sTime = CMTime(seconds: seekSec, preferredTimescale: 600)
                            player.seek(to: sTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
                                Task { @MainActor in
                                    guard let self, let player, finished,
                                          self.isCurrent(player, item: item, generation: generation) else { return }
                                    self.isVideoReady = true
                                    guard self.isPlaying, !self.wasUserPaused else { return }
                                    self.playWithCurrentSpeed()
                                }
                            }
                        } else {
                            self.isVideoReady = true
                            guard self.isPlaying, !self.wasUserPaused else { return }
                            self.playWithCurrentSpeed()
                        }
                    } else {
                        self.isVideoReady = true
                        guard self.isPlaying, !self.wasUserPaused else { return }
                        self.playWithCurrentSpeed()
                    }
                } else if observedItem.status == .failed {
                    let errorDesc = String(describing: observedItem.error)
                    AppDiagnostics.shared.log("[ClipPlayback] AVPlayerItem failed for clip=\(clip.id): \(errorDesc)")

                    let isUnsupportedFormat = errorDesc.contains("-11848") || errorDesc.contains("-15517")
                    if isUnsupportedFormat && !self.currentQualityUrls.isEmpty {
                        if let fallback = self.currentQualityUrls.first(where: { $0.value != self.currentPlayingUrl }) {
                            AppDiagnostics.shared.log("[ClipPlayback] Unsupported format detected, falling back to quality=\(fallback.key)")
                            self.switchStream(to: fallback.value, qualityKey: fallback.key)
                            return
                        }
                    }

                    if self.retryCount < 2 {
                        self.retryCount += 1
                        ClipStreamResolver.shared.invalidate(clipId: clip.id)
                        self.setupPlayer(for: clip, isRetry: true)
                    } else {
                        self.isResolving = false
                        self.hasError = true
                    }
                }
            }
        }

        playerTimeStatusObserver?.invalidate()
        playerTimeStatusObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            Task { @MainActor [weak self] in
                guard let self, self.canPlay, self.session.accepts(generation), self.activePlayer === observedPlayer else { return }
                if observedPlayer.timeControlStatus == .playing {
                    self.isVideoReady = true
                    self.isResolving = false
                    self.hasError = false
                }
            }
        }

        if let oldObserver = timeObserver {
            player.removeTimeObserver(oldObserver)
            timeObserver = nil
        }
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        self.timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak player] time in
            guard let self, let player, self.canPlay, self.session.accepts(generation), self.activePlayer === player, self.isPlaying, !self.isScrubbing else { return }
            let currentSec = CMTimeGetSeconds(time)
            guard currentSec.isFinite else { return }

            let clipDur = max(1.0, clip.endTime - clip.startTime)
            let elapsed = max(0.0, currentSec - clip.startTime)
            self.clipProgress = min(1.0, max(0.0, elapsed / clipDur))

            // Keep session position fresh in memory
            if currentSec > (clip.startTime + 0.5) && currentSec < (clip.endTime - 0.75) {
                ClipSessionProgressStore.shared.savePosition(currentSec, for: clip.id)
            }

            // Loop back to start or auto-advance when video reaches or exceeds clip.endTime
            if currentSec >= clip.endTime {
                ClipSessionProgressStore.shared.clearPosition(for: clip.id)
                if let onClipEnded = self.onClipEnded {
                    onClipEnded()
                } else {
                    self.seekToStart(for: clip)
                }
            }
        }
    }

    private func prewarmNext(after currentClip: MovieClip, in allClips: [MovieClip]) {
        guard !allClips.isEmpty, let currentIndex = allClips.firstIndex(where: { $0.id == currentClip.id }) else { return }
        let nextIndex = currentIndex + 1
        let nextNextIndex = currentIndex + 2
        let prevIndex = currentIndex - 1

        let nextClip = (nextIndex < allClips.count) ? allClips[nextIndex] : nil
        let nextNextClip = (nextNextIndex < allClips.count) ? allClips[nextNextIndex] : nil
        let prevClip = (prevIndex >= 0) ? allClips[prevIndex] : nil

        prewarmTask?.cancel()
        prewarmTask = Task { [weak self] in
            guard let self else { return }

            // 1. Pre-resolve stream for next clip into RAM cache and warm up network
            if let nextClip {
                if let playbackInfo = await ClipStreamResolver.shared.resolveClip(for: nextClip) {
                    guard !Task.isCancelled else { return }
                    var req = URLRequest(url: playbackInfo.url)
                    for (k, v) in playbackInfo.headers { req.setValue(v, forHTTPHeaderField: k) }
                    _ = try? await URLSession.shared.data(for: req)
                    AppDiagnostics.shared.log("[ClipPlayback] ⚡️ Stream pre-warmed for next clip=\(nextClip.id) title=\(nextClip.title)")
                }
            }

            // 2. Pre-resolve stream URLs for nextNextClip and prevClip into memory cache
            if let nextNextClip, !Task.isCancelled {
                _ = await ClipStreamResolver.shared.resolveClip(for: nextNextClip)
            }
            if let prevClip, !Task.isCancelled {
                _ = await ClipStreamResolver.shared.resolveClip(for: prevClip)
            }
        }
    }

    private func isCurrent(_ player: AVPlayer, item: AVPlayerItem?, generation: UUID) -> Bool {
        canPlay && session.accepts(generation) && activePlayer === player && player.currentItem === item
    }

    private func seekAndResume(player: AVPlayer, to time: CMTime, completesScrubbing: Bool = false) {
        let generation = session.generation
        let item = player.currentItem
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
            Task { @MainActor in
                guard let self, let player, finished,
                      self.isCurrent(player, item: item, generation: generation) else { return }
                if completesScrubbing { self.isScrubbing = false }
                if self.isPlaying && !self.wasUserPaused { self.playWithCurrentSpeed() }
            }
        }
    }

    func seekToStart(for clip: MovieClip) {
        guard canPlay, let player = activePlayer else { return }
        ClipSessionProgressStore.shared.clearPosition(for: clip.id)
        targetStartSec = clip.startTime
        seekAndResume(player: player, to: CMTime(seconds: clip.startTime, preferredTimescale: 600))
    }

    func playWithCurrentSpeed() {
        guard canPlay, !wasUserPaused, let player = activePlayer else { return }
        player.rate = isFastForwarding ? 2.0 : playbackSpeed
        isPlaying = true
    }

    func setQuality(_ quality: String) {
        // Выше 1080p не переключаемся: кодек с балансира не поддерживается iPhone
        if quality != "Авто", (Int(quality.replacingOccurrences(of: "p", with: "")) ?? 0) > 1080 {
            return
        }
        currentQuality = quality
        UserDefaults.standard.set(quality, forKey: "sloosh_moments_quality")
        ToastManager.shared.show(title: "Качество: \(quality)", icon: "gearshape.fill", iconColor: .white)

        // Если для выбранного качества есть отдельный URL (например, 1080p или 720p), переключаем поток с сохранением таймкода
        if let targetUrl = currentQualityUrls[quality], targetUrl != currentPlayingUrl {
            switchStream(to: targetUrl, qualityKey: quality)
            return
        }

        applyQuality(quality, to: activePlayer?.currentItem)
    }

    private func switchStream(to newUrl: URL, qualityKey: String) {
        guard canPlay, let player = activePlayer, let clip = currentClip else { return }
        let currentTime = player.currentTime()
        let generation = session.generation

        currentPlayingUrl = newUrl
        let asset = AVURLAsset(url: newUrl, options: ["AVURLAssetHTTPHeaderFieldsKey": currentHeaders])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 10.0
        applyQuality(qualityKey, to: item)

        playerStatusObserver?.invalidate()
        playerStatusObserver = item.observe(\.status, options: [.new]) { [weak self, weak player] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self, let player, self.currentClipId == clip.id,
                      self.isCurrent(player, item: observedItem, generation: generation) else { return }
                if observedItem.status == .readyToPlay {
                    self.isVideoReady = true
                    self.seekAndResume(player: player, to: currentTime)
                } else if observedItem.status == .failed {
                    AppDiagnostics.shared.log("[ClipPlayback] Quality switch failed for quality=\(qualityKey): \(String(describing: observedItem.error))")
                }
            }
        }

        player.replaceCurrentItem(with: item)
    }

    func applyQuality(_ quality: String, to item: AVPlayerItem?) {
        guard let item else { return }
        switch quality {
        case "2160p", "4K":
            item.preferredMaximumResolution = CGSize(width: 3840, height: 2160)
            item.preferredPeakBitRate = 0
        case "1440p":
            item.preferredMaximumResolution = CGSize(width: 2560, height: 1440)
            item.preferredPeakBitRate = 0
        case "1080p":
            item.preferredMaximumResolution = CGSize(width: 1920, height: 1080)
            item.preferredPeakBitRate = 0
        case "720p":
            item.preferredMaximumResolution = CGSize(width: 1280, height: 720)
            item.preferredPeakBitRate = 4_500_000
        case "480p":
            item.preferredMaximumResolution = CGSize(width: 854, height: 480)
            item.preferredPeakBitRate = 2_000_000
        case "360p":
            item.preferredMaximumResolution = CGSize(width: 640, height: 360)
            item.preferredPeakBitRate = 1_000_000
        default: // "Авто" or unparsed
            if quality.hasSuffix("p"), let h = Int(quality.replacingOccurrences(of: "p", with: "")) {
                let w = Int(Double(h) * (16.0 / 9.0))
                item.preferredMaximumResolution = CGSize(width: w, height: h)
                item.preferredPeakBitRate = 0
            } else {
                item.preferredMaximumResolution = .zero
                item.preferredPeakBitRate = 0
            }
        }
    }

    func setSpeed(_ speed: Float) {
        playbackSpeed = speed
        if canPlay && isPlaying && !isFastForwarding {
            activePlayer?.rate = speed
        }
        let label = speed == 1.0 ? "1.0x (Обычная)" : (speed == Float(Int(speed)) ? "\(Int(speed)).0x" : String(format: "%.2gx", speed))
        ToastManager.shared.show(title: "Скорость: \(label)", icon: "gauge.with.needle.fill", iconColor: .white)
    }

    func fetchMasterPlaylistQualities(url: URL, headers: [String: String]) async {
        guard canPlay else { return }
        let generation = session.generation
        guard url.path.hasSuffix(".m3u8") || url.absoluteString.contains(".m3u8") else { return }
        var request = URLRequest(url: url)
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        request.timeoutInterval = 4.0
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        guard canPlay, session.accepts(generation), !Task.isCancelled else { return }
        let regex = try? NSRegularExpression(pattern: "RESOLUTION=\\d+x(\\d+)", options: [])
        let matches = regex?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
        var heights: Set<Int> = []
        for match in matches {
            if match.numberOfRanges > 1,
               let range = Range(match.range(at: 1), in: text),
               let h = Int(text[range]) {
                heights.insert(h)
            }
        }
        // Выше 1080p не предлагаем: кодек таких дорожек с балансира не поддерживается iPhone
        let cappedHeights = heights.filter { $0 <= 1080 }
        if !cappedHeights.isEmpty {
            let sortedHeights = cappedHeights.sorted(by: >)
            var list = ["Авто"]
            for h in sortedHeights {
                list.append("\(h)p")
            }
            await MainActor.run {
                self.availableQualities = list
            }
        }
    }

    func beginScrubbing() {
        isScrubbing = true
        activePlayer?.pause()
    }

    func scrubToProgress(_ progress: Double, for clip: MovieClip) {
        guard let player = activePlayer else { return }
        let clipDur = max(1.0, clip.endTime - clip.startTime)
        let targetSec = clip.startTime + (clipDur * max(0.0, min(1.0, progress)))
        let time = CMTime(seconds: targetSec, preferredTimescale: 600)
        clipProgress = progress
        player.seek(to: time, toleranceBefore: CMTime(seconds: 0.15, preferredTimescale: 600), toleranceAfter: CMTime(seconds: 0.15, preferredTimescale: 600))
    }

    func endScrubbing(at progress: Double, for clip: MovieClip) {
        guard let player = activePlayer else {
            isScrubbing = false
            return
        }
        let clipDur = max(1.0, clip.endTime - clip.startTime)
        let targetSec = clip.startTime + (clipDur * max(0.0, min(1.0, progress)))
        let time = CMTime(seconds: targetSec, preferredTimescale: 600)
        clipProgress = progress
        if targetSec > (clip.startTime + 0.5) && targetSec < (clip.endTime - 0.75) {
            ClipSessionProgressStore.shared.savePosition(targetSec, for: clip.id)
        }
        seekAndResume(player: player, to: time, completesScrubbing: true)
    }

    func seekToProgress(_ progress: Double, for clip: MovieClip) {
        endScrubbing(at: progress, for: clip)
    }

    func togglePlayPause() {
        guard canPlay else { return }
        guard let player = activePlayer else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
            wasUserPaused = true
        } else {
            wasUserPaused = false
            isPlaying = true
            if isVideoReady { playWithCurrentSpeed() }
        }
    }

    func startFastForward() {
        guard canPlay, let player = activePlayer, isPlaying else { return }
        isFastForwarding = true
        player.rate = 2.0
    }

    func stopFastForward() {
        guard let player = activePlayer else {
            isFastForwarding = false
            return
        }
        isFastForwarding = false
        if canPlay && isPlaying {
            player.rate = playbackSpeed
        } else {
            player.pause()
        }
    }

    func saveCurrentSessionPosition() {
        guard let clip = currentClip,
              let player = activePlayer else { return }
        let currentSec = CMTimeGetSeconds(player.currentTime())
        guard currentSec.isFinite else { return }
        if currentSec > (clip.startTime + 0.5) && currentSec < (clip.endTime - 0.75) {
            ClipSessionProgressStore.shared.savePosition(currentSec, for: clip.id)
            AppDiagnostics.shared.log("[ClipSessionProgress] Saved session progress for clip=\(clip.id): \(currentSec)s")
        } else if currentSec >= (clip.endTime - 0.75) {
            ClipSessionProgressStore.shared.clearPosition(for: clip.id)
        }
    }

    func pause(userInitiated: Bool = false) {
        saveCurrentSessionPosition()
        activePlayer?.pause()
        isPlaying = false
        isFastForwarding = false
        if userInitiated {
            wasUserPaused = true
        }
    }

    func resume(for clip: MovieClip?, allClips: [MovieClip] = []) {
        guard canPlay, let clip else { return }
        wasUserPaused = false
        if activePlayer == nil || currentClipId != clip.id {
            setupPlayer(for: clip, allClips: allClips)
        } else {
            isPlaying = true
            if isVideoReady { playWithCurrentSpeed() }
        }
    }

    func resumeIfAppropriate(for clip: MovieClip?, allClips: [MovieClip] = []) {
        guard canPlay, let clip else { return }
        // onAppear, .task and eligibility changes can all arrive in one frame.
        // Do not cancel/restart an in-flight resolution of this same moment.
        if currentClipId == clip.id && isResolving { return }
        if activePlayer == nil || currentClipId != clip.id {
            setupPlayer(for: clip, allClips: allClips, preserveUserPause: true)
        } else if !wasUserPaused {
            resume(for: clip, allClips: allClips)
        }
    }

    func cleanupActivePlayerOnly() {
        session.invalidate()
        isPlaying = false
        saveCurrentSessionPosition()
        resolvePlaybackTask?.cancel()
        resolvePlaybackTask = nil
        playerStatusObserver?.invalidate()
        playerStatusObserver = nil
        playerTimeStatusObserver?.invalidate()
        playerTimeStatusObserver = nil

        if let observer = timeObserver, let player = activePlayer {
            player.removeTimeObserver(observer)
            timeObserver = nil
        }
        activePlayer?.pause()
        activePlayer?.cancelPendingPrerolls()
        activePlayer?.currentItem?.cancelPendingSeeks()
        activePlayer?.replaceCurrentItem(with: nil)
        activePlayer = nil
    }

    func cleanup() {
        cleanupActivePlayerOnly()

        prewarmTask?.cancel()
        prewarmTask = nil

        isVideoReady = false
        isResolving = false
        hasError = false
        clipProgress = 0.0
        isFastForwarding = false
        didPerformInitialSeek = false
        currentQualityUrls = [:]
        currentHeaders = [:]
        currentPlayingUrl = nil
    }
}

// MARK: - Video Scale Mode for Clips

public enum ClipScalingMode: String, CaseIterable {
    case fit = "fit"     // "В кадре" - native aspect ratio with cinema ambient glow
    case fill = "fill"   // "9:16" - zoomed to fill vertical viewport
}

// MARK: - Clips Bottom Layout Metrics
//
// Единый источник истины для нижней раскладки карточки момента: отступ под плавающий
// таб-бар, высота полосы прогресса и симметричные зазоры вокруг неё.
private enum ClipBottomLayout {
    static let scrubberHeight: CGFloat = 16.0
    static let symmetricalGap: CGFloat = 12.0
    static let tabBarClearanceWithHomeIndicator: CGFloat = 84.0
    static let tabBarClearanceCompact: CGFloat = 52.0

    static func tabBarClearance(bottomSafeArea: CGFloat) -> CGFloat {
        bottomSafeArea > 20 ? tabBarClearanceWithHomeIndicator : tabBarClearanceCompact
    }

    /// Отступ от нижнего края экрана до нижней границы полосы прогресса.
    static func scrubberBottomInset(bottomSafeArea: CGFloat) -> CGFloat {
        tabBarClearance(bottomSafeArea: bottomSafeArea) + symmetricalGap
    }
}

// MARK: - Clips Feed View

public struct ClipsFeedView: View {
    public let customClips: [MovieClip]?
    public let initialClipId: String?
    public let isModal: Bool
    public let isSelected: Bool
    @State private var isScreenVisible = false
    @ObservedObject private var playbackFocus = PlaybackFocus.shared

    private var allowsPlayback: Bool {
        ClipPlaybackEligibility(
            isVisible: isScreenVisible,
            isSelected: isSelected,
            isSceneActive: scenePhase == .active,
            isCovered: ClipPlaybackCoverage(
                showsMessenger: showsMessenger,
                showsDetails: selectedDetailsMedia != nil,
                showsAuthorProfile: selectedAuthorUser != nil,
                showsMainPlayer: fullPlayerConfig != nil,
                showsShareSheet: sharingClip != nil,
                showsDeleteConfirmation: showDeleteConfirmation,
                showsComments: showCommentsForClip != nil
            ).blocksPlayback,
            hasMainPlayer: playbackFocus.hasMainPlayer
        ).allowsPlayback
    }

    private func updatePlaybackEligibility() {
        playback.setPlaybackEnabled(allowsPlayback)
        if allowsPlayback {
            setupPlaybackCallbacks()
            ensurePlaybackStarted()
        }
    }

    private func routeToMessengerIfNeeded() {
        guard !isModal, customClips == nil else { return }
        guard deepLinkManager.targetChatPeer != nil || deepLinkManager.targetChannel != nil else { return }
        showCommentsForClip = nil
        sharingClip = nil
        selectedDetailsMedia = nil
        selectedAuthorUser = nil
        fullPlayerConfig = nil
        if !showsMessenger {
            showsMessenger = true
        }
    }

    @StateObject private var clipsRepo = ClipsRepository.shared
    @StateObject private var authRepo = AuthRepository.shared
    @StateObject private var playback = ClipPlaybackCoordinator()
    @ObservedObject private var messengerRepo = MessengerRepository.shared
    @ObservedObject private var deepLinkManager = DeepLinkManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss

    @State private var showsMessenger: Bool = false
    @State private var commentsSheetDetent: PresentationDetent = .fraction(0.65)
    @State private var selectedDetailsMedia: (movieId: String, mediaType: String)? = nil
    @State private var selectedAuthorUser: SlooshUser? = nil

    @AppStorage("clipsVideoScaleMode") private var clipScaleModeRaw: String = ClipScalingMode.fit.rawValue
    @AppStorage("sloosh_clips_autoscroll") private var autoScrollNext: Bool = false
    @AppStorage("preferredStreamSource") private var preferredSource: MediaStreamSource = .source1

    private var currentScaleMode: ClipScalingMode {
        ClipScalingMode(rawValue: clipScaleModeRaw) ?? .fit
    }

    private var activeClips: [MovieClip] {
        if let customClips, !customClips.isEmpty {
            let repoById = Dictionary(uniqueKeysWithValues: clipsRepo.clips.map { ($0.id, $0) })
            return customClips.compactMap { clip -> MovieClip? in
                if deletedModalClipIds.contains(clip.id) { return nil }
                return repoById[clip.id] ?? clip
            }
        }
        return clipsRepo.clips
    }

    @State private var deletedModalClipIds: Set<String> = []

    @State private var isInterfaceHidden: Bool = false
    @State private var currentClipId: String?
    @State private var settledClipId: String?
    @State private var scrollPhase: ScrollPhase = .idle
    @State private var clipToDelete: MovieClip?
    @State private var showDeleteConfirmation: Bool = false
    @State private var isDeletingClip: Bool = false
    @State private var showCommentsForClip: MovieClip?
    @State private var sharingClip: MovieClip?
    @State private var fullPlayerConfig: PlayerConfig?
    @State private var showBigHeart: Bool = false
    @State private var bigHeartPosition: CGPoint = .zero
    @State private var isTextExpanded: Bool = false
    @State private var isScrubbing: Bool = false
    @State private var lastTapTime: Date = Date.distantPast
    @State private var scrollOffsetY: CGFloat = 0.0

    private enum ClipsSheetDestination: Identifiable {
        case comments(MovieClip)
        case share(MovieClip)

        var id: String {
            switch self {
            case .comments(let clip): return "comments_\(clip.id)"
            case .share(let clip): return "share_\(clip.id)"
            }
        }
    }

    private var activeClipsSheet: Binding<ClipsSheetDestination?> {
        Binding(
            get: {
                if let clip = sharingClip { return .share(clip) }
                if let clip = showCommentsForClip { return .comments(clip) }
                return nil
            },
            set: { newValue in
                switch newValue {
                case .comments(let clip):
                    sharingClip = nil
                    showCommentsForClip = clip
                case .share(let clip):
                    showCommentsForClip = nil
                    sharingClip = clip
                case .none:
                    showCommentsForClip = nil
                    sharingClip = nil
                }
            }
        )
    }

    private var currentVisibleClip: MovieClip? {
        let targetId = settledClipId ?? currentClipId
        if let targetId {
            return activeClips.first(where: { $0.id == targetId })
        }
        return activeClips.first
    }

    public init(customClips: [MovieClip]? = nil, initialClipId: String? = nil, isModal: Bool = false, isSelected: Bool? = nil) {
        self.customClips = customClips
        self.initialClipId = initialClipId
        self.isModal = isModal
        // Non-modal callers must explicitly supply selection. A modal owns its
        // own visible screen, independent of the tab behind it.
        self.isSelected = isSelected ?? isModal
        let startingId = initialClipId ?? customClips?.first?.id ?? ClipsRepository.shared.clips.first?.id
        _currentClipId = State(initialValue: startingId)
        _settledClipId = State(initialValue: startingId)
    }

    public var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let topSafeArea = proxy.safeAreaInsets.top
                let bottomSafeArea = proxy.safeAreaInsets.bottom
                let fullWidth = proxy.size.width
                let fullHeight = proxy.size.height + topSafeArea + bottomSafeArea

                ZStack(alignment: .top) {
                    Color.black.ignoresSafeArea()

                    if (customClips == nil && clipsRepo.isLoading && activeClips.isEmpty) {
                        VStack(spacing: 16) {
                            ProgressView()
                                .tint(.white)
                            Text("Загрузка моментов...")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if activeClips.isEmpty {
                        emptyStateView
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        momentsHeaderView(width: fullWidth, topSafeArea: topSafeArea, fullHeight: fullHeight)
                    } else {
                        feedScrollView(width: fullWidth, height: fullHeight, topSafeArea: topSafeArea, bottomSafeArea: bottomSafeArea)

                        feedViewProgressBar(bottomSafeArea: bottomSafeArea)

                        momentsHeaderView(width: fullWidth, topSafeArea: topSafeArea, fullHeight: fullHeight)
                            .opacity(isInterfaceHidden ? 0.0 : 1.0)
                            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: isInterfaceHidden)
                    }
                }
                .ignoresSafeArea()
            }
            .onAppear {
                isScreenVisible = true
                updatePlaybackEligibility()
                routeToMessengerIfNeeded()
            }
            .onDisappear {
                isScreenVisible = false
                playback.setPlaybackEnabled(false)
            }
            .onChange(of: isSelected) { _, selected in
                if selected {
                    routeToMessengerIfNeeded()
                }
            }
            .onChange(of: deepLinkManager.targetChatPeer) { _, newPeer in
                if newPeer != nil {
                    routeToMessengerIfNeeded()
                }
            }
            .onChange(of: deepLinkManager.targetChannel) { _, newChannel in
                if newChannel != nil {
                    routeToMessengerIfNeeded()
                }
            }
            .toolbarVisibility(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $showsMessenger) {
                MessengerView()
            }
            .navigationDestination(isPresented: Binding(
                get: { selectedDetailsMedia != nil },
                set: { if !$0 { selectedDetailsMedia = nil } }
            )) {
                if let media = selectedDetailsMedia {
                    DetailsView(movieId: media.movieId, mediaType: media.mediaType)
                }
            }
            .navigationDestination(isPresented: Binding(
                get: { selectedAuthorUser != nil },
                set: { if !$0 { selectedAuthorUser = nil } }
            )) {
                if let user = selectedAuthorUser {
                    UserProfileDetailView(user: user, chatContext: false)
                }
            }
        }
        .preferredColorScheme(.dark)
        .environment(\.colorScheme, .dark)
        .autoRetryOnReconnect(when: activeClips.isEmpty || playback.hasError) {
            if customClips == nil && activeClips.isEmpty {
                await clipsRepo.fetchFeed(forceRefresh: true)
            }
            if let current = activeClips.first(where: { $0.id == (settledClipId ?? currentClipId) }) ?? activeClips.first {
                currentClipId = current.id
                settledClipId = current.id
                if playback.hasError || playback.activePlayer == nil {
                    playback.setupPlayer(for: current, allClips: activeClips, isRetry: false)
                }
            }
        }
        .task {
            ensurePlaybackStarted()
            if customClips == nil {
                await clipsRepo.fetchFeed()
                ensurePlaybackStarted()
            }
        }
        .sheet(item: activeClipsSheet) { sheet in
            switch sheet {
            case .comments(let clip):
                ClipCommentsSheetView(clip: clip) { user in
                    showCommentsForClip = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        selectedAuthorUser = user
                    }
                }
                .presentationDetents([.fraction(0.65)], selection: $commentsSheetDetent)
                .presentationBackgroundInteraction(.enabled(upThrough: .fraction(0.65)))
            case .share(let clip):
                ShareToFriendSheet(clip: clip)
            }
        }
        .fullScreenCover(item: $fullPlayerConfig, onDismiss: {
            fullPlayerConfig = nil
            updatePlaybackEligibility()
        }) { config in
            PlayerView(config: config)
                .preferredColorScheme(.dark)
                .environment(\.colorScheme, .dark)
        }
        .onChange(of: allowsPlayback) { _, _ in
            updatePlaybackEligibility()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            playback.setPlaybackEnabled(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            playback.setPlaybackEnabled(false)
        }
        .alert("Удалить момент?", isPresented: $showDeleteConfirmation, presenting: clipToDelete) { clip in
            Button("Отмена", role: .cancel) {
                clipToDelete = nil
            }
            Button("Удалить", role: .destructive) {
                deletedModalClipIds.insert(clip.id)
                executeDeleteClip(clip)
            }
        } message: { _ in
            Text("Вы уверены, что хотите удалить этот момент? Это действие нельзя отменить.")
        }
        .onChange(of: autoScrollNext) { _, _ in
            setupPlaybackCallbacks()
        }
    }

    // MARK: - Dynamic Header Scroll Blur (Matches HomeView liquid glass style)

    private func headerBlurOpacity(height: CGFloat) -> Double {
        guard height > 0 else { return 0.0 }
        let offset = scrollOffsetY
        let distFromPage: CGFloat
        if offset < 0 {
            distFromPage = abs(offset)
        } else {
            let remainder = offset.truncatingRemainder(dividingBy: height)
            distFromPage = min(remainder, height - remainder)
        }
        // At rest, distance is 0 (< 1.5pt threshold). No blur when player is idle.
        guard distFromPage > 1.5 else { return 0.0 }
        let progress = min(1.0, Double((distFromPage - 1.5) / 32.0))
        return progress
    }

    private func momentsHeaderView(width: CGFloat, topSafeArea: CGFloat, fullHeight: CGFloat) -> some View {
        let statusBarClearance = max(topSafeArea, 47.0) + 16.0
        let blurOpacity = headerBlurOpacity(height: fullHeight)

        return VStack(spacing: 0) {
            // Status bar clearance (keeps title comfortable below Dynamic Island / notch)
            Color.clear
                .frame(height: statusBarClearance)
                .allowsHitTesting(false)

            // Header title bar (perfectly symmetrical with matching 44x44 balances on left and right)
            HStack(spacing: 0) {
                if isModal {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.white)
                            .glassForeground()
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.glassPress)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Назад")
                    .padding(.leading, 16)
                } else {
                    Button {
                        showsMessenger = true
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "bubble.left.and.bubble.right.fill")
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(.white)
                                .glassForeground()
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())

                            if messengerRepo.totalUnreadCount > 0 {
                                Text("\(messengerRepo.totalUnreadCount)")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color.red)
                                    .clipShape(Capsule())
                                    .offset(x: -2, y: 4)
                            }
                        }
                    }
                    .buttonStyle(.glassPress)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Чаты")
                    .padding(.leading, 16)
                }

                Spacer(minLength: 0)

                Text("Моменты")
                    .font(.system(size: 17, weight: .semibold))
                    .backdropForeground()
                    .shadow(color: Color.black.opacity(0.4), radius: 6, x: 0, y: 2)
                    .allowsHitTesting(false)

                Spacer(minLength: 0)

                if let clip = currentVisibleClip {
                    actionsMenuView(for: clip)
                        .padding(.trailing, 16)
                } else {
                    Color.clear
                        .frame(width: 44, height: 44)
                        .padding(.trailing, 16)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 44)
        }
        .frame(width: width)
        .background(
            VariableBlurView(tintOpacity: 1.0)
                .padding(.bottom, -30)
                .ignoresSafeArea(edges: .top)
                .opacity(blurOpacity)
                .animation(.easeInOut(duration: 0.2), value: blurOpacity)
                .allowsHitTesting(false)
        )
        .ignoresSafeArea(edges: .top)
        .opacity(showCommentsForClip != nil ? 0.0 : 1.0)
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: showCommentsForClip != nil)
    }

    // MARK: - Actions Menu (Quality, Speed, Scale, Share, Delete for author)

    private func actionsMenuView(for clip: MovieClip) -> some View {
        Menu {
            // 1. Качество
            Menu {
                ForEach(playback.availableQualities, id: \.self) { quality in
                    Button {
                        playback.setQuality(quality)
                    } label: {
                        HStack {
                            Text(quality)
                            if playback.currentQuality == quality {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("Качество (\(playback.currentQuality))", systemImage: "gearshape")
            }

            // 2. Скорость
            Menu {
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { (speed: Double) in
                    let s = Float(speed)
                    Button {
                        playback.setSpeed(s)
                    } label: {
                        HStack {
                            Text(speedLabel(for: s))
                            if abs(playback.playbackSpeed - s) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("Скорость (\(playback.speedLabel))", systemImage: "gauge.with.needle")
            }

            // 3. Источник видео
            Menu {
                ForEach(MediaStreamSource.allCases) { source in
                    Button {
                        if preferredSource != source {
                            preferredSource = source
                            ToastManager.shared.show(title: "Источник: \(source.settingsTitle)", icon: "server.rack", iconColor: .white)
                            ClipStreamResolver.shared.clearCache()
                            playback.setupPlayer(for: clip, allClips: activeClips, isRetry: true)
                        }
                    } label: {
                        HStack {
                            Text(source.settingsTitle)
                            if preferredSource == source {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("Источник (\(preferredSource.settingsTitle))", systemImage: "server.rack")
            }

            // 4. Масштаб видео
            Menu {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
                        clipScaleModeRaw = ClipScalingMode.fit.rawValue
                    }
                } label: {
                    HStack {
                        Text("В кадре (16:9)")
                        if currentScaleMode == .fit {
                            Image(systemName: "checkmark")
                        }
                    }
                }

                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
                        clipScaleModeRaw = ClipScalingMode.fill.rawValue
                    }
                } label: {
                    HStack {
                        Text("Во весь экран (9:16)")
                        if currentScaleMode == .fill {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            } label: {
                Label("Масштаб", systemImage: "aspectratio")
            }

            Divider()

            // 4. Поделиться моментом
            Button {
                shareClip(clip)
            } label: {
                Label("Поделиться", systemImage: "paperplane")
            }

            // 5. Скачать фрагмент момента
            Button {
                ClipDownloader.shared.download(clip: clip)
            } label: {
                Label("Скачать момент", systemImage: "arrow.down.circle")
            }

            // 5. Автоперелистывание
            Button {
                autoScrollNext.toggle()
                let title = autoScrollNext ? "Автоперелистывание включено" : "Автоперелистывание выключено"
                let icon = autoScrollNext ? "play.square.stack.fill" : "play.square.stack"
                ToastManager.shared.show(title: title, icon: icon, iconColor: .white)
            } label: {
                Label {
                    Text("Автоперелистывание")
                } icon: {
                    Image(systemName: autoScrollNext ? "checkmark.circle.fill" : "play.square.stack")
                }
            }

            // 6. Скрыть интерфейс
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    isInterfaceHidden = true
                }
                ToastManager.shared.show(
                    title: "Интерфейс скрыт",
                    subtitle: "Нажмите на экран, чтобы вернуть",
                    icon: "eye.slash.fill",
                    iconColor: .white,
                    duration: 2.5
                )
            } label: {
                Label("Скрыть интерфейс", systemImage: "eye.slash")
            }

            // 7. Удалить момент (только для автора)
            if isAuthor(of: clip) {
                Divider()

                Button(role: .destructive) {
                    confirmDelete(clip: clip)
                } label: {
                    Label {
                        Text("Удалить момент")
                    } icon: {
                        if let img = UIImage(systemName: "trash")?.withTintColor(.systemRed, renderingMode: .alwaysOriginal) {
                            Image(uiImage: img)
                        } else {
                            Image(systemName: "trash")
                        }
                    }
                }
                .tint(.red)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .glassForeground()
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(), in: .circle)
                .contentShape(Circle())
        }
        .tint(.white)
        .buttonStyle(.plain)
    }

    private func speedLabel(for speed: Float) -> String {
        if speed == 1.0 {
            return "1.0x (Обычная)"
        } else if speed == Float(Int(speed)) {
            return "\(Int(speed)).0x"
        } else {
            return String(format: "%.2gx", speed)
        }
    }

    private func isAuthor(of clip: MovieClip) -> Bool {
        let currentUserId = authRepo.currentUser?.id
        let guestId = "guest_\(UIDevice.current.identifierForVendor?.uuidString ?? "user")"
        if let currentUserId, !currentUserId.isEmpty, clip.authorId == currentUserId {
            return true
        }
        if clip.authorId == guestId {
            return true
        }
        if authRepo.isAdmin {
            return true
        }
        return false
    }

    private func confirmDelete(clip: MovieClip) {
        clipToDelete = clip
        showDeleteConfirmation = true
    }

    private func executeDeleteClip(_ clip: MovieClip) {
        isDeletingClip = true
        Task {
            do {
                let nextClip = activeClips.first(where: { $0.id != clip.id })
                try await clipsRepo.deleteClip(clipId: clip.id)
                ToastManager.shared.show(title: "Момент удалён", icon: "trash.fill", iconColor: .red)
                if (settledClipId == clip.id) || (currentClipId == clip.id) {
                    if let nextClip {
                        currentClipId = nextClip.id
                        settledClipId = nextClip.id
                        playback.setupPlayer(for: nextClip, allClips: activeClips)
                    } else {
                        currentClipId = nil
                        settledClipId = nil
                        playback.cleanup()
                    }
                }
            } catch {
                ToastManager.shared.show(title: "Не удалось удалить", icon: "exclamationmark.triangle.fill", iconColor: .orange)
            }
            isDeletingClip = false
            clipToDelete = nil
        }
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        Group {
            if !NetworkMonitor.shared.isConnected {
                AppEmptyStateView.networkError {
                    Task {
                        await clipsRepo.fetchFeed(forceRefresh: true)
                        if let first = activeClips.first {
                            currentClipId = first.id
                            settledClipId = first.id
                            playback.setupPlayer(for: first, allClips: activeClips)
                        }
                    }
                }
            } else {
                AppEmptyStateView(
                    icon: "sparkles.tv",
                    title: "Здесь будут моменты из фильмов",
                    description: "Смотрите фильмы и сериалы в sloosh, вырезайте сцены в плеере и делитесь ими с друзьями.",
                    action: .init(label: "Обновить", style: .glass) {
                        Task {
                            await clipsRepo.fetchFeed(forceRefresh: true)
                            if let first = activeClips.first {
                                currentClipId = first.id
                                settledClipId = first.id
                                playback.setupPlayer(for: first, allClips: activeClips)
                            }
                        }
                    }
                )
            }
        }
    }

    // MARK: - Feed Scroll View

    private func feedScrollView(width: CGFloat, height: CGFloat, topSafeArea: CGFloat, bottomSafeArea: CGFloat) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 0) {
                ForEach(activeClips) { clip in
                    clipCard(clip, width: width, height: height, topSafeArea: topSafeArea, bottomSafeArea: bottomSafeArea)
                        .frame(width: width, height: height)
                        .id(clip.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $currentClipId)
        // Нативный прогрессивный блюр у нижнего края — тот же `.soft` scroll edge
        // effect, что на экране деталей: видео плавно «растворяется» под таб-баром.
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .onScrollPhaseChange { oldPhase, newPhase in
            scrollPhase = newPhase
            AppDiagnostics.shared.log("[ClipsFeedView] Scroll phase changed from \(oldPhase) to \(newPhase)")
            if newPhase == .idle {
                handleClipSettled()
            }
        }
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.y
        } action: { oldOffset, newOffset in
            if abs(newOffset - scrollOffsetY) > 0.5 {
                scrollOffsetY = newOffset
            }
            // If scroll offset landed exactly on a page boundary while idle
            if !scrollPhase.isScrolling && isOffsetAtRest(newOffset, height: height) {
                handleClipSettled()
            }
        }
        .ignoresSafeArea()
        .refreshable {
            await clipsRepo.fetchFeed(forceRefresh: true)
        }
        .onChange(of: currentClipId) { oldId, newId in
            AppDiagnostics.shared.log("[ClipsFeedView] currentClipId changed from \(String(describing: oldId)) to \(String(describing: newId)) (phase: \(scrollPhase))")
            isTextExpanded = false
            // CRITICAL: Only transition playback if scroll is completely idle / settled!
            // During active dragging (tracking / decelerating), do NOT start the new clip!
            if !scrollPhase.isScrolling {
                handleClipSettled()
            }
        }
    }

    // MARK: - Fixed Progress Bar Overlay

    /// Полоса прогресса текущего момента.
    ///
    /// Рисуется оверлеем ПОВЕРХ ленты, а не внутри карточки: нативный нижний scroll edge
    /// effect (`.scrollEdgeEffectStyle(.soft, for: .bottom)`) размывает контент у края
    /// скролла, и полоса прогресса выглядела «запотевшей». Как сиблинг ScrollView она
    /// остаётся идеально резкой, а пустой слот в карточке сохраняет геометрию пагинга.
    private func feedViewProgressBar(bottomSafeArea: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            if let clip = currentVisibleClip {
                ClipProgressBarView(
                    progressObserver: playback.progressObserver,
                    clip: clip,
                    playback: playback,
                    isResolving: playback.isResolving,
                    isVideoReady: playback.isVideoReady,
                    isScrubbing: $isScrubbing
                )
                .padding(.horizontal, 16)
                .frame(height: ClipBottomLayout.scrubberHeight)
                .padding(.bottom, ClipBottomLayout.scrubberBottomInset(bottomSafeArea: bottomSafeArea))
                .opacity((showCommentsForClip != nil || isInterfaceHidden) ? 0.0 : 1.0)
                .animation(.spring(response: 0.28, dampingFraction: 0.85), value: showCommentsForClip != nil || isInterfaceHidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(showCommentsForClip == nil && !isInterfaceHidden)
    }

    private func handleClipSettled() {
        guard allowsPlayback else { return }
        guard let targetId = currentClipId,
              let clip = activeClips.first(where: { $0.id == targetId }) else { return }

        if targetId == settledClipId {
            return
        }

        AppDiagnostics.shared.log("[ClipsFeedView] Settled on new clip=\(clip.id) title=\(clip.title)")
        settledClipId = targetId
        playback.setupPlayer(for: clip, allClips: activeClips)
        Task {
            await clipsRepo.registerView(for: clip.id)
        }
    }

    private func isOffsetAtRest(_ offset: CGFloat, height: CGFloat) -> Bool {
        guard height > 0 else { return true }
        let remainder = offset.truncatingRemainder(dividingBy: height)
        let dist = min(remainder, height - remainder)
        return dist < 1.0
    }

    private func setupPlaybackCallbacks() {
        guard allowsPlayback else {
            playback.onClipEnded = nil
            return
        }
        playback.onClipEnded = {
            guard allowsPlayback else { return }
            if autoScrollNext {
                advanceToNextClip()
            } else if let clip = currentVisibleClip {
                playback.seekToStart(for: clip)
            }
        }
    }

    private func advanceToNextClip() {
        guard let activeId = settledClipId ?? currentClipId,
              let currentIndex = activeClips.firstIndex(where: { $0.id == activeId }) else { return }
        let nextClip: MovieClip
        if currentIndex + 1 < activeClips.count {
            nextClip = activeClips[currentIndex + 1]
        } else if let first = activeClips.first {
            nextClip = first
        } else {
            return
        }
        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
            self.currentClipId = nextClip.id
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if self.settledClipId != nextClip.id && self.currentClipId == nextClip.id {
                self.handleClipSettled()
            }
        }
    }

    // MARK: - Clip Card

    private func clipCard(_ clip: MovieClip, width: CGFloat, height: CGFloat, topSafeArea: CGFloat, bottomSafeArea: CGFloat) -> some View {
        let isCurrent = (settledClipId == clip.id) || (settledClipId == nil && (currentClipId == clip.id || clip.id == activeClips.first?.id))

        // The vertical player area extends precisely to the phone's status bar
        let topClearance: CGFloat = topSafeArea

        // Floating Liquid Glass tab bar clearance ensuring progress bar never touches or overlaps navbar
        let tabBarClearance = ClipBottomLayout.tabBarClearance(bottomSafeArea: bottomSafeArea)
        let scrubberHeight = ClipBottomLayout.scrubberHeight
        let symmetricalGap = ClipBottomLayout.symmetricalGap

        // Strictly symmetrical gaps: symmetricalGap between player and scrubber, and symmetricalGap between scrubber and navbar
        let totalBottomClearance = tabBarClearance + (symmetricalGap * 2) + scrubberHeight
        let availableHeight = max(200.0, height - topClearance - totalBottomClearance)

        return VStack(spacing: 0) {
            // 1. Top clearance under status bar
            Color.clear
                .frame(width: width, height: topClearance)

            // 2. Video Container with smooth concentric corner radius (38pt = 22pt button radius + 16pt margin)
            videoCardContainer(clip, width: width, height: availableHeight, isCurrent: isCurrent)
                .clipShape(RoundedRectangle(cornerRadius: 38, style: .continuous))

            // 3. Symmetrical gap between video card and progress bar
            Color.clear
                .frame(width: width, height: symmetricalGap)

            // 4. Progress bar slot. Сама полоса рисуется фиксированным оверлеем над
            //    ScrollView (`feedViewProgressBar`): нативный `.soft` scroll edge effect
            //    размывает всё, что лежит внутри скролла у нижнего края, из-за чего
            //    прогресс выглядел «запотевшим». Слот оставлен пустым, чтобы высота
            //    страницы и пагинг остались ровно такими же.
            Color.clear
                .frame(height: scrubberHeight)

            // 5. Symmetrical gap between progress bar and floating tab bar
            Color.clear
                .frame(width: width, height: symmetricalGap)

            // 6. Bottom Tab Bar clearance (safely above the floating Liquid Glass tab bar)
            Color.clear
                .frame(width: width, height: tabBarClearance)
        }
        .frame(width: width, height: height)
        .background(Color.black)
    }

    // MARK: - Video Card Container

    private func videoCardContainer(_ clip: MovieClip, width: CGFloat, height: CGFloat, isCurrent: Bool) -> some View {
        let isCommentsOpen = (showCommentsForClip != nil)
        let isOverlayHidden = isScrubbing || playback.isFastForwarding || isCommentsOpen || isInterfaceHidden
        let effectiveScaleMode: ClipScalingMode = isCommentsOpen ? .fit : currentScaleMode
        let effectiveVideoGravity: AVLayerVideoGravity = effectiveScaleMode == .fit ? .resizeAspect : .resizeAspectFill
        let commentsShift: CGFloat = isCommentsOpen ? -(height * 0.28) : 0.0

        return ZStack {
            // 1. Sharp Video Player Layer (Single Dedicated AVPlayerLayer, always attached to hardware compositor)
            if isCurrent, let player = playback.activePlayer {
                VideoLayerView(
                    player: player,
                    videoGravity: effectiveVideoGravity
                )
                .frame(width: width, height: height)
                .offset(y: commentsShift)
                .clipped()
                .animation(.spring(response: 0.38, dampingFraction: 0.82), value: isCommentsOpen)
            }

            // 2. Initial Poster Placeholder (fades out smoothly when video is ready to play)
            if !playback.isVideoReady {
                if let backdrop = clip.backdropPath ?? clip.posterPath, let url = resolveImageUrl(path: backdrop) {
                    AsyncCachedImage(url: url) {
                        Color.black
                    } content: { img in
                        Image(uiImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: width, height: height)
                            .clipped()
                            .scaleEffect(1.25)
                            .saturation(1.4)
                            .blur(radius: 28)
                            .overlay(Color.black.opacity(0.42))
                    } fallback: {
                        Color.black
                    }
                    .frame(width: width, height: height)
                    .clipped()
                    .allowsHitTesting(false)
                    .transition(.opacity)
                } else {
                    Color.black
                }
            }

            // 3. Unified Touch & Gesture Interaction Surface: Tap for Play/Pause, Vertical Drag for Scrolling, Hold for 2x Acceleration
            unifiedGestureZone(for: clip)
                .frame(width: width, height: height)
                .zIndex(1)

            // 6. Play / Pause Indicator in Center (Liquid Glass with Spring Animation, perfectly centered)
            if !playback.isPlaying && isCurrent && playback.isVideoReady && !isOverlayHidden {
                Image(systemName: "play.fill")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(.white)
                    .glassForeground()
                    .frame(width: 72, height: 72)
                    .glassEffect(in: .circle)
                    .clipShape(Circle())
                    .transition(
                        .asymmetric(
                            insertion: .scale(scale: 0.5).combined(with: .opacity),
                            removal: .scale(scale: 1.25).combined(with: .opacity)
                        )
                    )
                    .allowsHitTesting(false)
            }

            // 7. 2x Fast-Forward Indicator Badge (Matches scrubbing time capsule style and animation)
            VStack {
                Spacer()

                if playback.isFastForwarding {
                    HStack(spacing: 7) {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 14, weight: .bold))

                        Text("2X")
                            .font(.system(size: 17, weight: .bold).monospacedDigit())
                    }
                    .foregroundStyle(.white)
                    .glassForeground()
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .glassEffect(in: .capsule)
                    .padding(.bottom, 24)
                    .transition(
                        .asymmetric(
                            insertion: .scale(scale: 0.75).combined(with: .opacity).combined(with: .offset(y: 12)),
                            removal: .scale(scale: 0.85).combined(with: .opacity).combined(with: .offset(y: -8))
                        )
                    )
                }
            }
            .animation(.spring(response: 0.32, dampingFraction: 0.72), value: playback.isFastForwarding)
            .allowsHitTesting(false)
            .zIndex(5)

            // 6. Big Heart Explosion on Double-Tap
            if showBigHeart {
                Image(systemName: "heart.fill")
                    .font(.system(size: 80))
                    .foregroundStyle(Color.red)
                    .position(bigHeartPosition)
                    .scaleEffect(showBigHeart ? 1.25 : 0.4)
                    .opacity(showBigHeart ? 1.0 : 0.0)
                    .animation(.spring(response: 0.35, dampingFraction: 0.6), value: showBigHeart)
                    .allowsHitTesting(false)
            }

            // 9. Playback Error & Retry Indicator
            if isCurrent && playback.hasError && !isOverlayHidden {
                Button {
                    playback.setupPlayer(for: clip, allClips: activeClips, isRetry: false)
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.system(size: 38))
                            .foregroundStyle(.white)

                        Text("Ошибка загрузки")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)

                        Text("Нажмите, чтобы повторить")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .glassEffect(in: .rect(cornerRadius: 16))
                }
                .buttonStyle(.plain)
            }

            // 10. Bottom Overlays (Left Info & Symmetrical Right Action Rail)
            VStack(spacing: 0) {
                Spacer()

                HStack(alignment: .bottom, spacing: 8) {
                    leftInfoView(clip: clip)

                    Spacer(minLength: 4)

                    rightRailView(clip: clip)
                }
                .padding(.leading, 16)
                .padding(.trailing, 16)
                .padding(.bottom, 16)
            }
            .opacity(isOverlayHidden ? 0.0 : 1.0)
            .animation(.spring(response: 0.28, dampingFraction: 0.85), value: isOverlayHidden)
            .allowsHitTesting(!isOverlayHidden)
            .zIndex(10)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 38, style: .continuous))
    }

    // MARK: - Unified Gesture Handling Zone

    private func unifiedGestureZone(for clip: MovieClip) -> some View {
        ClipInteractiveGestureView(
            isScrubbing: isScrubbing,
            isPlaying: playback.isPlaying,
            onTap: { location in
                handleCenterTap(at: location, for: clip)
            },
            onStartFastForward: {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                    playback.startFastForward()
                }
                SlooshHaptics.lift()
            },
            onStopFastForward: {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                    playback.stopFastForward()
                }
            }
        )
    }

    private func handleCenterTap(at location: CGPoint, for clip: MovieClip) {
        if isInterfaceHidden {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                isInterfaceHidden = false
            }
            return
        }
        if showCommentsForClip != nil {
            showCommentsForClip = nil
            return
        }
        let now = Date()
        if now.timeIntervalSince(lastTapTime) < 0.28 {
            // Double tap detected: spawn heart like & ensure video plays
            lastTapTime = .distantPast
            triggerDoubleTapLike(for: clip, at: location == .zero ? CGPoint(x: 200, y: 350) : location)
            if !playback.isPlaying {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                    playback.togglePlayPause()
                }
            }
        } else {
            // Instant 0ms Single Tap Play/Pause
            lastTapTime = now
            withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                playback.togglePlayPause()
            }
        }
    }

    // MARK: - Left Info View

    private func leftInfoView(clip: MovieClip) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            // Movie / Series Logo (with text fallback) - Tapping opens Movie Details
            logoOrTitleView(clip: clip)
                .contentShape(Rectangle())
                .onTapGesture {
                    selectedDetailsMedia = (movieId: String(clip.mediaId), mediaType: clip.mediaType)
                }

            // Season, Episode & Voiceover Capsule
            subtitleInfoView(clip: clip)

            // Author Caption / Description Capsule (Expandable on tap)
            authorCaptionView(clip: clip)

            // Pure Liquid Glass "Смотреть" Button (Bold, styled like Main Screen, pure Liquid Glass)
            Button {
                SlooshHaptics.action()
                openFullMovie(clip: clip)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 13, weight: .bold))

                    Text("Смотреть")
                        .font(.system(size: 14, weight: .bold))
                }
                .foregroundStyle(.white)
                .glassForeground()
                .padding(.horizontal, 16)
                .frame(height: 38)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .buttonStyle(.glassPress)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func resolveImageUrl(path: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        if path.hasPrefix("http://") || path.hasPrefix("https://") {
            return URL(string: path)
        }
        if let normalized = normalizeImageUrl(path: path) {
            return URL(string: normalized)
        }
        return nil
    }

    @ViewBuilder
    private func logoOrTitleView(clip: MovieClip) -> some View {
        if let url = resolveImageUrl(path: clip.logoPath) {
            AsyncCachedImage(url: url) {
                fallbackTitleText(clip: clip)
            } content: { image in
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxHeight: 36, alignment: .leading)
            } fallback: {
                fallbackTitleText(clip: clip)
            }
        } else {
            fallbackTitleText(clip: clip)
        }
    }

    private func fallbackTitleText(clip: MovieClip) -> some View {
        Text(clip.title)
            .font(.system(size: 16, weight: .bold))
            .backdropForeground()
            .lineLimit(1)
    }

    @ViewBuilder
    private func subtitleInfoView(clip: MovieClip) -> some View {
        let hasSeries = clip.season != nil && clip.episode != nil
        let hasTranslation = clip.translationName != nil && !(clip.translationName?.isEmpty ?? true)

        if hasSeries || hasTranslation {
            Button {
                selectedDetailsMedia = (movieId: String(clip.mediaId), mediaType: clip.mediaType)
            } label: {
                HStack(spacing: 5) {
                    if let s = clip.season, let e = clip.episode {
                        Text("\(s) сезон, \(e) серия")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)

                        if let tr = clip.translationName, !tr.isEmpty {
                            Text("•")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.45))

                            Text(cleanTranslationName(tr))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.92))
                                .lineLimit(1)
                        }
                    } else if let tr = clip.translationName, !tr.isEmpty {
                        Text(cleanTranslationName(tr))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .buttonStyle(.glassPress)
        }
    }

    @ViewBuilder
    private func authorCaptionView(clip: MovieClip) -> some View {
        let caption = clip.caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !caption.isEmpty {
            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                    isTextExpanded.toggle()
                }
            } label: {
                HStack(alignment: .bottom, spacing: 6) {
                    Text(caption)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(isTextExpanded ? 6 : 2)
                        .multilineTextAlignment(.leading)

                    if caption.count > 55 {
                        Text(isTextExpanded ? "скрыть" : "ещё")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.55))
                            .padding(.bottom, 1)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: isTextExpanded ? 16 : 18))
            }
            .buttonStyle(.glassPress)
        }
    }

    // MARK: - Right Rail View

    private func rightRailView(clip: MovieClip) -> some View {
        VStack(spacing: 12) {
            // Author Avatar (Liquid Glass Button)
            authorAvatarView(clip)

            // Like Button
            likeButtonView(clip)

            // Comments Button
            commentButtonView(clip)

            // Share Button
            shareButtonView(clip)

            // Scale Mode Toggle ("9:16" vs "В кадре")
            scaleModeButtonView

            // Circular Movie Poster Button (Opens DetailsView)
            moviePosterButtonView(clip: clip)
        }
        .frame(width: 36)
        .contentShape(Rectangle())
    }

    // MARK: - Movie Poster Circular Button (Opens DetailsView)

    private func moviePosterButtonView(clip: MovieClip) -> some View {
        Button {
            selectedDetailsMedia = (movieId: String(clip.mediaId), mediaType: clip.mediaType)
        } label: {
            Group {
                if let path = clip.posterPath, let url = resolveImageUrl(path: path) {
                    AsyncCachedImage(url: url) {
                        Circle().fill(Color.white.opacity(0.12))
                    } content: { img in
                        Image(uiImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 36, height: 36)
                            .clipShape(Circle())
                    } fallback: {
                        Image(systemName: "film")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 36, height: 36)
                    }
                } else {
                    Image(systemName: "film")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 36, height: 36)
                }
            }
            .frame(width: 36, height: 36)
            .contentShape(Circle())
        }
        .buttonStyle(.glassPress)
        .glassEffect(.regular.interactive(), in: .circle)
        .frame(width: 36, height: 36)
    }

    // MARK: - Author Avatar

    private func authorAvatarView(_ clip: MovieClip) -> some View {
        Button {
            selectedAuthorUser = SlooshUser(
                id: clip.authorId,
                displayName: clip.authorName,
                tag: nil,
                avatarUrl: clip.authorAvatar
            )
        } label: {
            SlooshAvatarView(
                avatarSource: clip.authorAvatar,
                fallbackText: clip.authorName,
                size: 36
            )
            .frame(width: 36, height: 36)
            .contentShape(Circle())
        }
        .buttonStyle(.glassPress)
        .glassEffect(.regular.interactive(), in: .circle)
        .frame(width: 36, height: 36)
    }

    // MARK: - Action Buttons

    private func likeButtonView(_ clip: MovieClip) -> some View {
        let isLiked = clipsRepo.isLiked(clipId: clip.id)

        return VStack(spacing: 4) {
            Button {
                SlooshHaptics.like()
                Task {
                    _ = await clipsRepo.toggleLike(for: clip.id)
                }
            } label: {
                HeartShape()
                    .fill(isLiked ? Color.red.opacity(0.92) : Color.white.opacity(0.001))
                    .frame(width: 36, height: 36)
                    .contentShape(HeartShape())
            }
            .buttonStyle(.glassPress)
            .contentShape(HeartShape())
            .glassEffect(.regular.interactive(), in: HeartShape())

            Text("\(clip.likesCount)")
                .font(.system(size: 11, weight: .semibold))
                .backdropForeground()
                .contentTransition(.numericText())
                .animation(.spring(response: 0.28, dampingFraction: 0.7), value: clip.likesCount)
                .contentShape(Rectangle())
                .onTapGesture {
                    SlooshHaptics.like()
                    Task {
                        _ = await clipsRepo.toggleLike(for: clip.id)
                    }
                }
        }
        .frame(width: 36)
    }

    private func commentButtonView(_ clip: MovieClip) -> some View {
        VStack(spacing: 4) {
            Button {
                showCommentsForClip = clip
            } label: {
                SpeechBubbleShape()
                    .fill(Color.white.opacity(0.001), style: FillStyle(eoFill: true))
                    .frame(width: 36, height: 36)
                    .contentShape(SpeechBubbleShape(), eoFill: true)
            }
            .buttonStyle(.glassPress)
            .contentShape(SpeechBubbleShape(), eoFill: true)
            .glassEffect(.regular.interactive(), in: SpeechBubbleShape())

            Text("\(clip.commentsCount)")
                .font(.system(size: 11, weight: .semibold))
                .backdropForeground()
                .contentShape(Rectangle())
                .onTapGesture {
                    showCommentsForClip = clip
                }
        }
        .frame(width: 36)
    }

    private func shareButtonView(_ clip: MovieClip) -> some View {
        VStack(spacing: 4) {
            Button {
                shareClip(clip)
            } label: {
                ShareArrowShape()
                    .fill(Color.white.opacity(0.001))
                    .frame(width: 36, height: 36)
                    .contentShape(ShareArrowShape())
            }
            .buttonStyle(.glassPress)
            .contentShape(ShareArrowShape())
            .glassEffect(.regular.interactive(), in: ShareArrowShape())

            Text("Поделиться")
                .font(.system(size: 9.5, weight: .semibold))
                .backdropForeground()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: true, vertical: false)
                .contentShape(Rectangle())
                .onTapGesture {
                    shareClip(clip)
                }
        }
        .frame(width: 36)
    }

    private var scaleModeButtonView: some View {
        VStack(spacing: 4) {
            Button {
                toggleScaleMode()
            } label: {
                AspectExpandShape()
                    .fill(Color.white.opacity(0.001))
                    .frame(width: 36, height: 36)
                    .contentShape(AspectExpandShape())
            }
            .buttonStyle(.glassPress)
            .contentShape(AspectExpandShape())
            .glassEffect(.regular.interactive(), in: AspectExpandShape())

            Text(currentScaleMode == .fit ? "9:16" : "В кадре")
                .font(.system(size: 9.5, weight: .semibold))
                .backdropForeground()
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: true, vertical: false)
                .animation(.spring(response: 0.35, dampingFraction: 0.75), value: currentScaleMode)
                .contentShape(Rectangle())
                .onTapGesture {
                    toggleScaleMode()
                }
        }
        .frame(width: 36)
    }

    private func toggleScaleMode() {
        SlooshHaptics.selection()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) {
            if currentScaleMode == .fit {
                clipScaleModeRaw = ClipScalingMode.fill.rawValue
                ToastManager.shared.show(title: "Режим: Во весь экран (9:16)", icon: "arrow.up.left.and.arrow.down.right", iconColor: .white)
            } else {
                clipScaleModeRaw = ClipScalingMode.fit.rawValue
                ToastManager.shared.show(title: "Режим: В кадре", icon: "arrow.down.right.and.arrow.up.left", iconColor: .white)
            }
        }
    }
}

// MARK: - Isolated Clip Buffering Wave View (Infinite fluid breathing light beam)

private struct ClipBufferingWaveView: View {
    let barHeight: CGFloat

    var body: some View {
        TimelineView(.animation) { timeline in
            waveContent(time: timeline.date.timeIntervalSinceReferenceDate)
        }
        .frame(height: barHeight)
        .clipShape(Capsule())
    }

    private func waveContent(time: Double) -> some View {
        let pulse: Double = (sin(time * 2.4) + 1.0) / 2.0
        let wave: CGFloat = CGFloat((sin(time * 1.6) + 1.0) / 2.0)
        let stretch: CGFloat = CGFloat(1.0 + 0.10 * sin(time * 3.2))

        return GeometryReader { p in
            let trackWidth: CGFloat = p.size.width
            let baseBeamWidth: CGFloat = max(56.0, trackWidth * 0.35)
            let dynamicBeamWidth: CGFloat = min(trackWidth * 0.65, baseBeamWidth * stretch)
            let travelDistance: CGFloat = max(0, trackWidth - dynamicBeamWidth)
            let xOffset: CGFloat = travelDistance * wave

            ZStack(alignment: .leading) {
                // 1. Ambient pulsing background track
                Capsule()
                    .fill(Color.white.opacity(0.18 + 0.06 * pulse))
                    .frame(width: trackWidth, height: barHeight)

                // 2. Liquid photon light beam (ultra-smooth sinusoidal Gaussian falloff, zero steps)
                Capsule()
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: Color.white.opacity(0.0), location: 0.0),
                                .init(color: Color.white.opacity(0.06), location: 0.12),
                                .init(color: Color.white.opacity(0.25), location: 0.28),
                                .init(color: Color.white.opacity(0.65), location: 0.42),
                                .init(color: Color.white.opacity(1.0), location: 0.50),
                                .init(color: Color.white.opacity(0.65), location: 0.58),
                                .init(color: Color.white.opacity(0.25), location: 0.72),
                                .init(color: Color.white.opacity(0.06), location: 0.88),
                                .init(color: Color.white.opacity(0.0), location: 1.0)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: dynamicBeamWidth, height: barHeight)
                    .offset(x: xOffset)
            }
            .frame(width: trackWidth, height: barHeight)
        }
    }
}

// MARK: - Isolated Clip Progress Bar View (Only redrawn when progress ticks)

private struct ClipProgressBarView: View {
    @ObservedObject var progressObserver: ClipProgressObserver
    let clip: MovieClip
    let playback: ClipPlaybackCoordinator
    let isResolving: Bool
    let isVideoReady: Bool
    @Binding var isScrubbing: Bool

    @State private var scrubProgress: Double = 0.0

    var body: some View {
        GeometryReader { barProxy in
            let totalWidth = barProxy.size.width
            let displayProgress = isScrubbing ? scrubProgress : progressObserver.progress
            let activeWidth = max(0, min(totalWidth, totalWidth * displayProgress))
            let barHeight: CGFloat = isScrubbing ? 8.0 : 4.5

            ZStack(alignment: .leading) {
                // Background Track
                Capsule()
                    .fill(Color.white.opacity(isScrubbing ? 0.35 : 0.22))
                    .frame(height: barHeight)

                if isResolving || !isVideoReady {
                    ClipBufferingWaveView(barHeight: barHeight)
                } else {
                    // Active Progress Track
                    Capsule()
                        .fill(Color.white)
                        .frame(width: activeWidth, height: barHeight)
                }
            }
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let rawPct = value.location.x / totalWidth
                        let pct = max(0.0, min(1.0, rawPct))
                        if !isScrubbing {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                                isScrubbing = true
                            }
                            playback.beginScrubbing()
                            SlooshHaptics.selection()
                        }
                        scrubProgress = pct
                        playback.scrubToProgress(pct, for: clip)
                    }
                    .onEnded { value in
                        let rawPct = value.location.x / totalWidth
                        let pct = max(0.0, min(1.0, rawPct))
                        scrubProgress = pct
                        playback.endScrubbing(at: pct, for: clip)
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                            isScrubbing = false
                        }
                    }
            )
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: barHeight)
        }
        .frame(height: 16)
        .overlay(alignment: .top) {
            timeBubbleOverlay
        }
    }

    @ViewBuilder
    private var timeBubbleOverlay: some View {
        if isScrubbing {
            let clipDur = clip.duration
            let currentSec = clip.startTime + (clipDur * scrubProgress)
            let elapsedSec = max(0, currentSec - clip.startTime)
            HStack(spacing: 6) {
                Text(formatClipTime(elapsedSec))
                    .font(.system(size: 17, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)

                Text("/")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.45))

                Text(formatClipTime(clipDur))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .glassEffect(in: .capsule)
            .offset(y: -64)
            .transition(
                .asymmetric(
                    insertion: .scale(scale: 0.75).combined(with: .opacity).combined(with: .offset(y: 12)),
                    removal: .scale(scale: 0.85).combined(with: .opacity).combined(with: .offset(y: -8))
                )
            )
            .animation(.spring(response: 0.32, dampingFraction: 0.72), value: isScrubbing)
        }
    }

    private func formatClipTime(_ seconds: Double) -> String {
        guard !seconds.isNaN && !seconds.isInfinite else { return "0:00" }
        let total = Int(max(0, seconds))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - Unified Clip Interactive Gesture View (Tap to pause/play, drag to scroll, hold for 2x)
// Built with UIKit UIGestureRecognizer so vertical dragging NEVER blocks parent UIScrollView paging.

private struct ClipInteractiveGestureView: View {
    let isScrubbing: Bool
    let isPlaying: Bool
    let onTap: (CGPoint) -> Void
    let onStartFastForward: () -> Void
    let onStopFastForward: () -> Void

    var body: some View {
        ClipGestureSurfaceRepresentable(
            isScrubbing: isScrubbing,
            isPlaying: isPlaying,
            onTap: onTap,
            onStartFastForward: onStartFastForward,
            onStopFastForward: onStopFastForward
        )
    }
}

private struct ClipGestureSurfaceRepresentable: UIViewRepresentable {
    let isScrubbing: Bool
    let isPlaying: Bool
    let onTap: (CGPoint) -> Void
    let onStartFastForward: () -> Void
    let onStopFastForward: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear

        let tapGesture = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tapGesture.cancelsTouchesInView = false
        tapGesture.delegate = context.coordinator
        view.addGestureRecognizer(tapGesture)

        let longPressGesture = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        longPressGesture.minimumPressDuration = 0.28
        longPressGesture.allowableMovement = 18
        longPressGesture.cancelsTouchesInView = true
        longPressGesture.delegate = context.coordinator
        view.addGestureRecognizer(longPressGesture)

        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        if coordinator.isAccelerating {
            coordinator.isAccelerating = false
            coordinator.parent.onStopFastForward()
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: ClipGestureSurfaceRepresentable
        var isAccelerating: Bool = false
        private var lastAccelerationEndTime: Date = .distantPast

        init(_ parent: ClipGestureSurfaceRepresentable) {
            self.parent = parent
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            guard !isAccelerating else { return }
            guard Date().timeIntervalSince(lastAccelerationEndTime) > 0.35 else { return }
            let location = recognizer.location(in: recognizer.view)
            parent.onTap(location)
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                if !parent.isScrubbing && parent.isPlaying {
                    isAccelerating = true
                    parent.onStartFastForward()
                }
            case .ended, .cancelled, .failed:
                if isAccelerating {
                    isAccelerating = false
                    lastAccelerationEndTime = Date()
                    parent.onStopFastForward()
                }
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if isAccelerating {
                return false
            }
            return true
        }
    }
}

extension ClipsFeedView {

    private func ensurePlaybackStarted() {
        guard allowsPlayback else { return }
        let targetId = settledClipId ?? currentClipId
        if let clipId = targetId, let clip = activeClips.first(where: { $0.id == clipId }) {
            settledClipId = clip.id
            currentClipId = clip.id
            playback.resumeIfAppropriate(for: clip, allClips: activeClips)
            Task {
                await clipsRepo.registerView(for: clip.id)
            }
        } else if let first = activeClips.first {
            currentClipId = first.id
            settledClipId = first.id
            playback.resumeIfAppropriate(for: first, allClips: activeClips)
            Task {
                await clipsRepo.registerView(for: first.id)
            }
        }
    }

    private func resumeActiveClip() {
        ensurePlaybackStarted()
    }

    private func triggerDoubleTapLike(for clip: MovieClip, at location: CGPoint) {
        bigHeartPosition = location
        withAnimation {
            showBigHeart = true
        }
        SlooshHaptics.like()

        Task {
            if !clipsRepo.isLiked(clipId: clip.id) {
                _ = await clipsRepo.toggleLike(for: clip.id)
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            withAnimation {
                showBigHeart = false
            }
        }
    }

    private func shareClip(_ clip: MovieClip) {
        sharingClip = clip
    }

    // MARK: - Open Full Movie

    private func openFullMovie(clip: MovieClip) {
        playback.pause()

        let config = PlayerConfig(
            iframeUrl: nil,
            title: clip.title,
            kpId: clip.kpId,
            season: clip.season,
            episode: clip.episode,
            voiceover: clip.translationName,
            streamUrl: nil,
            voices: clip.translationName != nil ? [clip.translationName!] : [],
            tmdbId: clip.tmdbId,
            posterUrl: clip.posterPath,
            backdropUrl: clip.backdropPath,
            logoUrl: clip.logoPath,
            initialPlaybackTime: clip.startTime
        )
        self.fullPlayerConfig = config
    }
}

// MARK: - Native Liquid Glass Shapes for Action Rail

/// Векторное скругленное сердце Безье для нативного Apple Liquid Glass (.glassEffect)
public struct HeartShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        let side = min(rect.width, rect.height)
        let x = rect.midX - side / 2
        let y = rect.midY - side / 2
        let w = side
        let h = side

        // Верхняя центральная выемка сердца
        let topNotch = CGPoint(x: x + w * 0.50, y: y + h * 0.26)
        path.move(to: topNotch)

        // Правая верхняя дуга
        path.addCurve(
            to: CGPoint(x: x + w * 0.96, y: y + h * 0.40),
            control1: CGPoint(x: x + w * 0.72, y: y + h * 0.04),
            control2: CGPoint(x: x + w * 1.00, y: y + h * 0.18)
        )

        // Правая сторона вниз к нижнему кончику
        path.addCurve(
            to: CGPoint(x: x + w * 0.50, y: y + h * 0.94),
            control1: CGPoint(x: x + w * 0.92, y: y + h * 0.64),
            control2: CGPoint(x: x + w * 0.68, y: y + h * 0.82)
        )

        // Левая сторона вверх от кончика к левой дуге
        path.addCurve(
            to: CGPoint(x: x + w * 0.04, y: y + h * 0.40),
            control1: CGPoint(x: x + w * 0.32, y: y + h * 0.82),
            control2: CGPoint(x: x + w * 0.08, y: y + h * 0.64)
        )

        // Левая верхняя дуга обратно к выемке
        path.addCurve(
            to: topNotch,
            control1: CGPoint(x: x + w * 0.00, y: y + h * 0.18),
            control2: CGPoint(x: x + w * 0.28, y: y + h * 0.04)
        )

        path.closeSubpath()
        return path
    }
}

/// Нативный круглый бабл с аккуратным хвостиком и 3 точками (комментарии) для Liquid Glass (.glassEffect)
public struct SpeechBubbleShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        let side = min(rect.width, rect.height)
        let x = rect.midX - side / 2
        let y = rect.midY - side / 2
        let w = side
        let h = side

        let cx = x + w * 0.48
        let cy = y + h * 0.44
        let r = w * 0.38

        let rad20 = 20.0 * Double.pi / 180.0
        let rad85 = 85.0 * Double.pi / 180.0

        let p20 = CGPoint(x: cx + r * CGFloat(cos(rad20)), y: cy + r * CGFloat(sin(rad20)))
        let p85 = CGPoint(x: cx + r * CGFloat(cos(rad85)), y: cy + r * CGFloat(sin(rad85)))
        let tip = CGPoint(x: x + w * 0.88, y: y + h * 0.86)

        // 1. Дуга круга от 85° (снизу) через лево и верх к 20° (справа)
        path.addArc(
            center: CGPoint(x: cx, y: cy),
            radius: r,
            startAngle: Angle(degrees: 85),
            endAngle: Angle(degrees: 20),
            clockwise: false
        )

        // 2. Плавная дуга от 20° к кончику хвостика
        path.addCurve(
            to: tip,
            control1: CGPoint(x: x + w * 0.84, y: y + h * 0.64),
            control2: CGPoint(x: x + w * 0.84, y: y + h * 0.76)
        )

        // 3. Линия от кончика хвостика обратно к нижнему краю круга (к 85°)
        path.addLine(to: p85)
        path.closeSubpath()

        // 4. Три круглые дырочки (Three dot holes) с противоположным направлением (clockwise: true)
        let dotR = w * 0.048
        let sp = w * 0.155

        path.addArc(center: CGPoint(x: cx - sp, y: cy), radius: dotR, startAngle: .zero, endAngle: Angle(degrees: 360), clockwise: true)
        path.closeSubpath()

        path.addArc(center: CGPoint(x: cx, y: cy), radius: dotR, startAngle: .zero, endAngle: Angle(degrees: 360), clockwise: true)
        path.closeSubpath()

        path.addArc(center: CGPoint(x: cx + sp, y: cy), radius: dotR, startAngle: .zero, endAngle: Angle(degrees: 360), clockwise: true)
        path.closeSubpath()

        return path
    }
}

/// Нативная изогнутая стрелка «Поделиться» для Liquid Glass (.glassEffect)
public struct ShareArrowShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        let side = min(rect.width, rect.height)
        let x = rect.midX - side / 2
        let y = rect.midY - side / 2
        let w = side
        let h = side

        // Наконечник стрелки сверху справа (вершина)
        let apex = CGPoint(x: x + w * 0.94, y: y + h * 0.28)
        path.move(to: apex)

        // Верхнее крыло наконечника
        path.addLine(to: CGPoint(x: x + w * 0.58, y: y + h * 0.06))

        // Верхняя внутренняя выемка наконечника
        path.addLine(to: CGPoint(x: x + w * 0.62, y: y + h * 0.22))

        // Верхний дугообразный край изогнутого тела стрелки
        path.addCurve(
            to: CGPoint(x: x + w * 0.08, y: y + h * 0.74),
            control1: CGPoint(x: x + w * 0.36, y: y + h * 0.24),
            control2: CGPoint(x: x + w * 0.14, y: y + h * 0.42)
        )

        // Нижнее основание тела стрелки
        path.addLine(to: CGPoint(x: x + w * 0.16, y: y + h * 0.92))

        // Нижний дугообразный край тела стрелки
        path.addCurve(
            to: CGPoint(x: x + w * 0.62, y: y + h * 0.52),
            control1: CGPoint(x: x + w * 0.22, y: y + h * 0.66),
            control2: CGPoint(x: x + w * 0.40, y: y + h * 0.52)
        )

        // Нижнее крыло наконечника
        path.addLine(to: CGPoint(x: x + w * 0.58, y: y + h * 0.70))

        // Возврат к вершине наконечника
        path.addLine(to: apex)

        path.closeSubpath()
        return path
    }
}

/// Нативная диагональная двойная стрелка масштабирования для Liquid Glass (.glassEffect)
public struct AspectExpandShape: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        var path = Path()
        let side = min(rect.width, rect.height)
        let x = rect.midX - side / 2
        let y = rect.midY - side / 2
        let w = side
        let h = side

        // 1. Верхний правый наконечник
        let topApex = CGPoint(x: x + w * 0.90, y: y + h * 0.10)
        path.move(to: topApex)

        // Левое крыло верхнего наконечника
        path.addLine(to: CGPoint(x: x + w * 0.54, y: y + h * 0.12))

        // Внутренняя выемка верхнего наконечника
        path.addLine(to: CGPoint(x: x + w * 0.64, y: y + h * 0.22))

        // Верхний диагональный край соединительного моста
        path.addLine(to: CGPoint(x: x + w * 0.22, y: y + h * 0.64))

        // Верхнее крыло нижнего левого наконечника
        path.addLine(to: CGPoint(x: x + w * 0.12, y: y + h * 0.54))

        // 2. Нижний левый наконечник (вершина)
        let bottomApex = CGPoint(x: x + w * 0.10, y: y + h * 0.90)
        path.addLine(to: bottomApex)

        // Правое крыло нижнего наконечника
        path.addLine(to: CGPoint(x: x + w * 0.46, y: y + h * 0.88))

        // Внутренняя выемка нижнего наконечника
        path.addLine(to: CGPoint(x: x + w * 0.36, y: y + h * 0.78))

        // Нижний диагональный край соединительного моста
        path.addLine(to: CGPoint(x: x + w * 0.78, y: y + h * 0.36))

        // Нижнее крыло верхнего правого наконечника
        path.addLine(to: CGPoint(x: x + w * 0.88, y: y + h * 0.46))

        // Возврат к вершине верхнего наконечника
        path.addLine(to: topApex)

        path.closeSubpath()
        return path
    }
}




