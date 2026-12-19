import SwiftUI
import UIKit
import AVKit
import Combine

extension ClipSessionProgressStore {
    private static var current: (scope: String, store: ClipSessionProgressStore)?

    static var shared: ClipSessionProgressStore {
        let scope = AuthRepository.shared.currentUser?.id ?? "guest"
        if let current, current.scope == scope { return current.store }
        current?.store.flush()
        let store = ClipSessionProgressStore(scope: scope)
        current = (scope, store)
        return store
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
    @Published private(set) var isBuffering = false
    private var activeSlot: ClipPlaybackSlot?
    private var nextSlot: ClipPlaybackSlot?
    private var nextClip: MovieClip?
    private var followingClip: MovieClip?
    private var lookupTask: Task<Void, Never>?
    private var bufferTask: Task<Void, Never>?
    private var qualityTask: Task<Void, Never>?
    private var endObserver: NSObjectProtocol?
    private var didHandleEnd = false
    private var startedAt: TimeInterval?
    private var seekID = UUID()
    let progress = ClipSessionProgressStore.shared
    private var timeObserver: Any?
    private var playerStatusObserver: NSKeyValueObservation?
    private var playerTimeStatusObserver: NSKeyValueObservation?
    private var startup: ClipStartupRace<ClipPlaybackSlot>?
    private var retryCount: Int = 0
    private var recoveringPrimary = false
    private(set) var wasUserPaused: Bool = false

    // Background Prewarming Task for Next Clips Stream Resolution
    private var prewarmTask: Task<Void, Never>?

    private var session = ClipPlaybackSession()
    var isEnabled: Bool { canPlay }
    var hasSession: Bool { isResolving || activePlayer != nil || hasError }

    private var canPlay: Bool {
        session.isEnabled && PlaybackFocus.shared.ownsMoment(self)
    }

    // Control Center makes the scene inactive without removing the feed.
    // Keep the layer attached, but invalidate every callback that could play audio.
    private var holdingFrame = false

    func holdCurrentFrame() {
        guard canPlay else { return }
        guard isVideoReady, activePlayer != nil, !didHandleEnd else {
            setPlaybackEnabled(false)
            return
        }
        session.setEnabled(false)
        holdingFrame = true
        pause()
        stopObservingPlayer()
        cancelPrewarm()
        isBuffering = false
        isScrubbing = false
        AppDiagnostics.shared.log("[ClipPlayback] holding frame")
    }

    func setPlaybackEnabled(_ enabled: Bool) {
        if enabled {
            guard PlaybackFocus.shared.claimMoment(self) else { return }
            session.setEnabled(true)
            if holdingFrame {
                holdingFrame = false
                guard let player = activePlayer, let item = player.currentItem,
                      item.status == .readyToPlay, let clip = currentClip,
                      player.currentTime().seconds < clip.endTime else {
                    cleanup()
                    return
                }
                attachPlayerObservers(player: player, item: item, clip: clip)
                monitorBuffer(for: clip)
                AppDiagnostics.shared.log("[ClipPlayback] restored frame paused=\(wasUserPaused)")
            }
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

    func setupPlayer(for clip: MovieClip, allClips: [MovieClip] = [], isRetry: Bool = false,
                     preserveUserPause: Bool = false, overrideQuality: String? = nil) {
        guard canPlay else { return }
        let quality = overrideQuality ?? currentQuality
        let prepared = !isRetry && nextSlot?.matches(clip, quality: quality) == true ? nextSlot : nil
        if prepared != nil { nextSlot = nil }
        cleanup()
        let generation = session.generation
        currentClip = clip
        currentClipId = clip.id
        if !isRetry {
            retryCount = 0
            recoveringPrimary = false
            if !preserveUserPause { wasUserPaused = false }
        }
        guard clip.startTime.isFinite, clip.endTime.isFinite, clip.startTime >= 0,
              clip.endTime > clip.startTime else {
            prepared?.discard()
            hasError = true
            return
        }
        if !isRetry || startedAt == nil { startedAt = ProcessInfo.processInfo.systemUptime }
        isPlaying = !wasUserPaused
        isResolving = true
        isScrubbing = false
        availableQualities = ["Авто"]
        let start = resumeTime(clip)
        clipProgress = (start - clip.startTime) / clip.duration
        updateQueue(allClips)
        let preference = ClipStreamResolver.source
        AppDiagnostics.shared.log("[ClipPlayback] start clip=\(clip.id) at=\(start) preferred=\(preference.rawValue) prepared=\(prepared != nil)")
        let race = ClipStartupRace<ClipPlaybackSlot>(
            preferBackup: preference == .source2, retry: retryCount, start: start,
            recoveringPrimary: recoveringPrimary
        ) { attempt in
            let began = ProcessInfo.processInfo.systemUptime
            AppDiagnostics.shared.log("[ClipPlayback] resolving clip=\(clip.id) attempt=\(attempt)")
            let slot = await Self.makeSlot(clip, quality: quality, start: start, attempt: attempt)
            guard !Task.isCancelled else { slot?.discard(); return nil }
            let ms = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
            AppDiagnostics.shared.log("[ClipPlayback] resolved clip=\(clip.id) attempt=\(attempt) resolveMs=\(ms) available=\(slot != nil)")
            return slot
        } completion: { [weak self] slot, index in
            guard let self, self.canPlay, self.session.accepts(generation) else {
                slot?.discard()
                return
            }
            self.startup = nil
            guard let slot, slot.player.currentItem === slot.item, slot.item.status == .readyToPlay else {
                slot?.discard()
                AppDiagnostics.shared.log("[ClipPlayback] exhausted sources clip=\(clip.id)")
                self.cleanup()
                self.hasError = true
                return
            }
            self.retryCount = index
            self.activate(slot, for: clip)
        }
        startup = race
        monitorBuffer(for: clip)
        race.begin(prepared: prepared)
    }

    private func resumeTime(_ clip: MovieClip) -> Double {
        ClipStreamPolicy.resumeTime(progress.getPosition(for: clip.id), start: clip.startTime, end: clip.endTime)
    }

    private static func makeSlot(_ clip: MovieClip, quality: String, start: Double, attempt: ClipStreamPolicy.Attempt,
                                 excludingSession: String? = nil) async -> ClipPlaybackSlot? {
        let preference = ClipStreamResolver.source
        let source: MediaStreamSource = attempt == .backup ? .source2 : .source1
        guard clip.startTime.isFinite, clip.endTime.isFinite, clip.startTime >= 0, clip.endTime > clip.startTime,
              !Task.isCancelled,
              let info = await ClipStreamResolver.shared.resolveClip(for: clip, source: source, refresh: attempt == .freshPrimary),
              !Task.isCancelled, preference == ClipStreamResolver.source else { return nil }
        // Adjacent moments often share a movie. Do not start a second
        // heartbeat on the same live session while the first is playing.
        if let excludingSession, excludingSession == info.edgeConfig?.sessionIdentity { return nil }
        do {
            let route = try await ClipStreamRoute(info, quality: quality, startTime: start,
                                                  cacheClip: attempt == .primary ? clip : nil)
            guard !Task.isCancelled, preference == ClipStreamResolver.source else {
                route.close()
                return nil
            }
            return ClipPlaybackSlot(clip: clip, info: info, route: route, quality: quality, source: source)
        } catch {
            if !Task.isCancelled { AppDiagnostics.shared.log("[ClipPlayback] route unavailable clip=\(clip.id)") }
            return nil
        }
    }

    private func activate(_ slot: ClipPlaybackSlot, for clip: MovieClip) {
        activeSlot = slot
        slot.activate()
        let keys = slot.info.qualityUrls.keys.filter { $0.hasSuffix("p") }
        availableQualities = ["Авто"] + keys.sorted { $0.localizedStandardCompare($1) == .orderedDescending }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        activePlayer = slot.player
        attachPlayerObservers(player: slot.player, item: slot.item, clip: clip)
        if let startedAt {
            let ms = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
            AppDiagnostics.shared.log("[ClipPlayback] positioned clip=\(clip.id) source=\(slot.source.rawValue) readyMs=\(ms)")
        }
        isVideoReady = true
        isResolving = false
        isBuffering = false
        if isPlaying && !wasUserPaused && !isScrubbing {
            slot.player.playImmediately(atRate: playbackSpeed)
        }
    }

    private func recover(_ clip: MovieClip, reason: String, quality: String? = nil) {
        guard canPlay, currentClipId == clip.id else { return }
        AppDiagnostics.shared.log("[ClipPlayback] recovery clip=\(clip.id) reason=\(reason) attempt=\(retryCount)")
        let upcoming = [nextClip, followingClip].compactMap { $0 }
        if quality == nil { ClipStreamResolver.shared.invalidate(clipId: clip.id) }
        if retryCount == 0 && activeSlot?.source == .source1 && ClipStreamResolver.source == .source1 {
            recoveringPrimary = true
        }
        guard ClipStreamPolicy.attempt(preferBackup: ClipStreamResolver.source == .source2,
                                       retry: retryCount + 1, recoveringPrimary: recoveringPrimary) != nil else {
            cleanup()
            hasError = true
            return
        }
        retryCount += 1
        setupPlayer(for: clip, allClips: [clip] + upcoming, isRetry: true,
                    overrideQuality: quality)
    }

    private func monitorBuffer(for clip: MovieClip) {
        let generation = session.generation
        bufferTask = Task { [weak self] in
            var stalled = 0
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let self, self.canPlay, self.session.accepts(generation) else { return }
                // Startup has its own per-source deadlines, including URL resolution.
                guard let player = self.activePlayer else { continue }
                if self.canPrefetch {
                    if let warm = self.nextSlot, warm.item.status == .failed {
                        // Do not retry a broken page every second while the visible
                        // clip loops. The foreground race can try either source.
                        warm.discard()
                        self.nextSlot = nil
                    } else if let warm = self.nextSlot, let clip = self.nextClip,
                              !warm.matches(clip, quality: self.currentQuality) {
                        self.cancelPrewarm()
                    }
                    self.prewarmNext()
                } else if self.prewarmTask != nil && (NetworkMonitor.shared.isLowPowerMode ||
                             NetworkMonitor.shared.isConstrained || !NetworkMonitor.shared.isConnected) {
                    self.cancelPrewarm()
                }
                if !self.isPlaying || self.isScrubbing || self.didHandleEnd || player.timeControlStatus == .playing {
                    stalled = 0
                } else {
                    stalled += 1
                }
                if self.isBuffering != (stalled >= 2) { self.isBuffering = stalled >= 2 }
                // A blocked backup segment can exhaust many mirrors. Bound
                // startup separately so the visible card can change source.
                let timeout = self.startedAt == nil ? 12 : 4
                if stalled >= timeout {
                    self.recover(clip, reason: "stall")
                    return
                }
            }
        }
    }

    func updateQueue(_ clips: [MovieClip], landing: String? = nil) {
        guard canPlay, let currentClipId else { return }
        let ids = ClipStreamPolicy.upcoming(in: clips.map(\.id), current: currentClipId, landing: landing)
        let first = ids.first.flatMap { id in clips.first { $0.id == id } }
        let second = ids.dropFirst().first.flatMap { id in clips.first { $0.id == id } }
        guard nextClip?.id != first?.id || followingClip?.id != second?.id else { return }
        if nextClip?.id != first?.id {
            cancelPrewarm()
            nextClip = first
        }
        lookupTask?.cancel()
        lookupTask = nil
        followingClip = second
        if activePlayer?.timeControlStatus == .playing {
            prewarmNext()
            if nextSlot != nil { lookupFollowing() }
        }
    }

    private func cancelPrewarm() {
        prewarmTask?.cancel()
        prewarmTask = nil
        lookupTask?.cancel()
        lookupTask = nil
        nextSlot?.discard()
        nextSlot = nil
    }

    private var canPrefetch: Bool {
        let network = NetworkMonitor.shared
        return canPlay && activePlayer?.timeControlStatus == .playing &&
            ClipStreamPolicy.canPrebuffer(connected: network.isConnected, constrained: network.isConstrained,
                                           lowPower: network.isLowPowerMode)
    }

    // Only one muted player. A second page can reuse a URL lookup on Wi-Fi,
    // without starting another HLS session or downloading its video.
    private func lookupFollowing() {
        guard lookupTask == nil, let followingClip, NetworkMonitor.shared.profile == .wifi else { return }
        let generation = session.generation
        lookupTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
            guard let self, self.canPrefetch, self.session.accepts(generation),
                  self.followingClip?.id == followingClip.id, NetworkMonitor.shared.profile == .wifi else { return }
            _ = await ClipStreamResolver.shared.resolveClip(for: followingClip, source: ClipStreamResolver.source)
        }
    }

    private func prewarmNext() {
        guard prewarmTask == nil, let nextClip, canPrefetch else { return }
        let generation = session.generation
        let quality = currentQuality
        prewarmTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, self.session.accepts(generation), self.nextClip?.id == nextClip.id else { return }
            guard self.canPrefetch else {
                self.prewarmTask = nil
                return
            }
            let start = self.resumeTime(nextClip)
            let attempt: ClipStreamPolicy.Attempt = ClipStreamResolver.source == .source2 ? .backup : .primary
            let slot = await Self.makeSlot(nextClip, quality: quality, start: start, attempt: attempt,
                                           excludingSession: self.activeSlot?.info.edgeConfig?.sessionIdentity)
            guard !Task.isCancelled, self.session.accepts(generation), self.canPlay,
                  self.nextClip?.id == nextClip.id, self.currentQuality == quality else {
                slot?.discard()
                return
            }
            guard self.canPrefetch else {
                slot?.discard()
                self.prewarmTask = nil
                return
            }
            self.nextSlot = slot
            slot?.prewarm(at: start)
            AppDiagnostics.shared.log("[ClipPlayback] prewarm clip=\(nextClip.id) player=\(slot != nil)")
            self.lookupFollowing()
        }
    }

    private func attachPlayerObservers(player: AVPlayer, item: AVPlayerItem, clip: MovieClip) {
        let generation = session.generation
        playerStatusObserver = item.observe(\.status, options: [.new, .initial]) { [weak self, weak player] observed, _ in
            Task { @MainActor in
                guard let self, let player, self.isCurrent(player, item: observed, generation: generation) else { return }
                if observed.status == .failed {
                    let error = observed.error as NSError?
                    let code = error?.code ?? 0
                    let status = observed.errorLog()?.events.last?.errorStatusCode ?? 0
                    AppDiagnostics.shared.log("[ClipPlayback] failed domain=\(error?.domain ?? "-") code=\(code) status=\(status)")
                    let alternative = self.activeSlot?.info.qualityUrls.first { $0.key != self.activeSlot?.quality }
                    self.recover(clip, reason: "item \(code)",
                                 quality: [-11848, -15517].contains(code) ? alternative?.key : nil)
                }
            }
        }
        playerTimeStatusObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, self.isCurrent(observed, item: item, generation: generation),
                      observed.timeControlStatus == .playing else { return }
                if let started = self.startedAt {
                    let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                    AppDiagnostics.shared.log("[ClipPlayback] playing clip=\(clip.id) startupMs=\(ms)")
                    self.startedAt = nil
                    item.preferredForwardBufferDuration = 6
                    if self.currentQuality == "Авто" {
                        ClipPlaybackSlot.applyQuality("Авто", to: item)
                    }
                }
                self.isBuffering = false
                if self.qualityTask == nil, self.availableQualities.count == 1, let route = self.activeSlot?.route {
                    self.qualityTask = Task { [weak self] in
                        guard !Task.isCancelled, let self, self.session.accepts(generation) else { return }
                        await self.fetchMasterPlaylistQualities(url: route.url, headers: route.headers)
                    }
                }
                self.prewarmNext()
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                              object: item, queue: .main) { [weak self, weak player] _ in
            Task { @MainActor in
                guard let self, let player, self.isCurrent(player, item: item, generation: generation),
                      self.isVideoReady, !self.didHandleEnd else { return }
                self.didHandleEnd = true
                self.progress.clearPosition(for: clip.id)
                if let onClipEnded = self.onClipEnded { onClipEnded() }
                else { self.seekToStart(for: clip) }
            }
        }
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak player] time in
            // AVFoundation delivers this callback on the explicit .main queue above.
            guard let self, let player else { return }
            MainActor.assumeIsolated {
                guard self.isCurrent(player, item: item, generation: generation),
                      self.isVideoReady, self.isPlaying, !self.didHandleEnd, !self.isScrubbing else { return }
                let seconds = time.seconds
                guard seconds.isFinite, seconds >= clip.startTime else { return }
                if self.activeSlot?.info.edgeConfig != nil {
                    self.activeSlot?.route.updateTime(seconds)
                }
                self.clipProgress = min(1, (seconds - clip.startTime) / clip.duration)
                if seconds > clip.startTime + 0.5 && seconds < clip.endTime - 0.75 {
                    self.progress.savePosition(seconds, for: clip.id)
                }
            }
        }
    }

    private func isCurrent(_ player: AVPlayer, item: AVPlayerItem?, generation: UUID) -> Bool {
        canPlay && session.accepts(generation) && activePlayer === player && player.currentItem === item
    }

    private func seekAndResume(player: AVPlayer, to time: CMTime, completesScrubbing: Bool = false,
                               retryInterrupted: Bool = true) {
        let generation = session.generation
        let item = player.currentItem
        let token = UUID()
        seekID = token
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
            Task { @MainActor in
                guard let self, let player, self.seekID == token,
                      self.isCurrent(player, item: item, generation: generation) else { return }
                if !finished, let clip = self.currentClip {
                    // A seek can be superseded without a stream failure. Keep
                    // the healthy item and retry the latest user target once.
                    if retryInterrupted, item?.status == .readyToPlay {
                        self.seekAndResume(player: player, to: time, completesScrubbing: completesScrubbing,
                                           retryInterrupted: false)
                        return
                    }
                    self.recover(clip, reason: "interrupted seek")
                    return
                }
                self.didHandleEnd = false
                if completesScrubbing { self.isScrubbing = false }
                if self.isPlaying && !self.wasUserPaused { self.playWithCurrentSpeed() }
            }
        }
    }

    func seekToStart(for clip: MovieClip) {
        guard canPlay, let player = activePlayer else { return }
        progress.clearPosition(for: clip.id)
        seekAndResume(player: player, to: CMTime(seconds: clip.startTime, preferredTimescale: 600))
    }

    func playWithCurrentSpeed() {
        guard canPlay, isVideoReady, !isScrubbing, !wasUserPaused, let player = activePlayer else { return }
        player.rate = isFastForwarding ? 2.0 : playbackSpeed
        isPlaying = true
    }

    func setQuality(_ quality: String) {
        // Выше 1080p не переключаемся: кодек с балансира не поддерживается iPhone
        if quality != "Авто", (Int(quality.replacingOccurrences(of: "p", with: "")) ?? 0) > 1080 {
            return
        }
        guard quality != currentQuality else { return }
        currentQuality = quality
        UserDefaults.standard.set(quality, forKey: "sloosh_moments_quality")
        ToastManager.shared.show(title: "Качество: \(quality)", icon: "gearshape.fill", iconColor: .white)

        if let clip = currentClip, activeSlot?.info.qualityUrls.isEmpty != true {
            setupPlayer(for: clip, allClips: [clip] + [nextClip, followingClip].compactMap { $0 }, preserveUserPause: true)
        } else {
            ClipPlaybackSlot.applyQuality(quality, to: activePlayer?.currentItem)
            cancelPrewarm()
            prewarmNext()
        }
    }

    func setSpeed(_ speed: Float) {
        playbackSpeed = speed
        if canPlay && isVideoReady && isPlaying && !isFastForwarding {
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
            self.availableQualities = list
        }
    }

    func beginScrubbing() {
        guard isVideoReady else { return }
        seekID = UUID()
        isScrubbing = true
        activePlayer?.pause()
    }

    func scrubToProgress(_ progress: Double, for clip: MovieClip) {
        guard isVideoReady, currentClipId == clip.id, let player = activePlayer else { return }
        let clipDur = max(1.0, clip.endTime - clip.startTime)
        let targetSec = clip.startTime + (clipDur * max(0.0, min(1.0, progress)))
        let time = CMTime(seconds: targetSec, preferredTimescale: 600)
        clipProgress = progress
        player.seek(to: time, toleranceBefore: CMTime(seconds: 0.15, preferredTimescale: 600), toleranceAfter: CMTime(seconds: 0.15, preferredTimescale: 600))
    }

    func endScrubbing(at progress: Double, for clip: MovieClip) {
        guard isVideoReady, currentClipId == clip.id, let player = activePlayer else {
            isScrubbing = false
            return
        }
        let clipDur = max(1.0, clip.endTime - clip.startTime)
        let targetSec = clip.startTime + (clipDur * max(0.0, min(1.0, progress)))
        let time = CMTime(seconds: targetSec, preferredTimescale: 600)
        clipProgress = progress
        if targetSec > (clip.startTime + 0.5) && targetSec < (clip.endTime - 0.75) {
            self.progress.savePosition(targetSec, for: clip.id)
        } else {
            self.progress.clearPosition(for: clip.id)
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
            saveCurrentSessionPosition()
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
        guard canPlay, isVideoReady, let player = activePlayer, isPlaying else { return }
        isFastForwarding = true
        player.rate = 2.0
    }

    func stopFastForward() {
        guard let player = activePlayer else {
            isFastForwarding = false
            return
        }
        isFastForwarding = false
        if canPlay && isVideoReady && isPlaying {
            player.rate = playbackSpeed
        } else {
            player.pause()
        }
    }

    func saveCurrentSessionPosition() {
        defer { progress.flush() }
        guard isVideoReady, !didHandleEnd, let clip = currentClip,
              let player = activePlayer else { return }
        let currentSec = CMTimeGetSeconds(player.currentTime())
        guard currentSec.isFinite else { return }
        if currentSec > (clip.startTime + 0.5) && currentSec < (clip.endTime - 0.75) {
            progress.savePosition(currentSec, for: clip.id)
            AppDiagnostics.shared.log("[ClipSessionProgress] Saved session progress for clip=\(clip.id): \(currentSec)s")
        } else if currentSec >= clip.startTime {
            progress.clearPosition(for: clip.id)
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
        if currentClipId == clip.id {
            updateQueue(allClips)
            if isResolving || hasError || (activePlayer != nil && isPlaying) { return }
        }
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
        startup?.cancel()
        startup = nil
        holdingFrame = false
        stopObservingPlayer()
        activeSlot?.discard()
        activeSlot = nil
        activePlayer = nil
    }

    private func stopObservingPlayer() {
        seekID = UUID()
        qualityTask?.cancel()
        qualityTask = nil
        bufferTask?.cancel()
        bufferTask = nil
        playerStatusObserver?.invalidate()
        playerStatusObserver = nil
        playerTimeStatusObserver?.invalidate()
        playerTimeStatusObserver = nil

        if let observer = timeObserver, let player = activePlayer {
            player.removeTimeObserver(observer)
            timeObserver = nil
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
    }

    func cleanup() {
        cleanupActivePlayerOnly()
        isScrubbing = false

        cancelPrewarm()
        isVideoReady = false
        isResolving = false
        hasError = false
        clipProgress = 0.0
        isFastForwarding = false
        nextClip = nil
        followingClip = nil
        didHandleEnd = false
        isBuffering = false
    }
}
