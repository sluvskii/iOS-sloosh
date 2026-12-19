import AVFoundation
import Foundation

/// A slot is either muted and preparing, or attached to the visible card.
/// Its route is never cached together with the short-lived provider URLs.
@MainActor
final class ClipPlaybackSlot: ClipStartupCandidate {
    let clipID: String
    let quality: String
    let source: MediaStreamSource
    let info: ResolvedClipPlayback
    let route: ClipStreamRoute
    let player: AVPlayer
    let item: AVPlayerItem
    private let created = Date()
    private var readiness: NSKeyValueObservation?
    private var target: Double?
    private var positioned = false
    private var seeking = false
    private var retried = false
    private var completion: ((Bool) -> Void)?
    private var prerolling = false

    init(clip: MovieClip, info: ResolvedClipPlayback, route: ClipStreamRoute,
         quality: String, source: MediaStreamSource) {
        clipID = clip.id
        self.info = info
        self.route = route
        self.quality = quality
        self.source = source
        let asset = AVURLAsset(url: route.url, options: ["AVURLAssetHTTPHeaderFieldsKey": route.headers])
        item = AVPlayerItem(asset: asset)
        item.forwardPlaybackEndTime = CMTime(seconds: clip.endTime, preferredTimescale: 600)
        item.preferredForwardBufferDuration = 2
        // Choose a light first rendition before AVPlayer starts loading.
        // Restore normal ABR once playback starts. Manual choices always win.
        Self.applyQuality(quality == "Авто" ? "720p" : quality, to: item)
        player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .pause
    }

    func matches(_ clip: MovieClip, quality: String) -> Bool {
        clip.id == clipID && self.quality == quality && source == ClipStreamResolver.source
            && item.status != .failed && Date().timeIntervalSince(created) < 120
    }

    func prewarm(at seconds: Double) {
        prepare(at: seconds) { [weak self] ready in
            guard let self, ready, self.player.status == .readyToPlay, self.player.rate == 0 else { return }
            self.prerolling = true
            self.player.preroll(atRate: 1) { _ in }
        }
    }

    func prepare(at seconds: Double, completion: @escaping (Bool) -> Void) {
        // A swipe takes over an in-flight prewarm without cancelling its seek.
        self.completion = completion
        if target == seconds {
            checkPosition()
            return
        }
        if prerolling {
            player.cancelPendingPrerolls()
            prerolling = false
        }
        target = seconds
        positioned = false
        retried = false
        readiness = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.checkPosition() }
        }
        // Like full movie playback, queue the seek as soon as the item is
        // attached. Never expose the opening frames of the full movie.
        seek(to: seconds)
    }

    private func seek(to seconds: Double) {
        seeking = true
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] done in
            Task { @MainActor in
                guard let self, self.target == seconds, self.player.currentItem === self.item else { return }
                self.seeking = false
                self.positioned = done
                self.checkPosition()
            }
        }
    }

    private func checkPosition() {
        guard let completion, let target, player.currentItem === item else { return }
        if item.status != .failed {
            guard item.status == .readyToPlay, !seeking else { return }
            // Some assets interrupt a seek queued before readiness. Only
            // retry that interrupted seek, never a successful prewarm.
            if !positioned && !retried {
                retried = true
                seek(to: target)
                return
            }
        }
        readiness = nil
        self.completion = nil
        let ready = positioned && item.status == .readyToPlay
        if !ready {
            let error = item.error as NSError?
            let code = error?.code ?? 0
            let event = item.errorLog()?.events.last
            let underlying = error?.userInfo[NSUnderlyingErrorKey] as? NSError
            AppDiagnostics.shared.log("[ClipPlayback] position failed clip=\(clipID) source=\(source.rawValue) domain=\(error?.domain ?? "-") code=\(code) underlying=\(underlying?.code ?? 0) status=\(event?.errorStatusCode ?? 0)")
        }
        completion(ready)
    }

    func activate() {
        if prerolling { player.cancelPendingPrerolls() }
        prerolling = false
        player.isMuted = false
    }

    func discard() {
        target = nil
        completion = nil
        readiness = nil
        player.pause()
        if prerolling { player.cancelPendingPrerolls() }
        item.cancelPendingSeeks()
        player.replaceCurrentItem(with: nil)
        route.close()
    }

    static func applyQuality(_ quality: String, to item: AVPlayerItem?) {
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
                item.preferredMaximumResolution = CGSize(width: 1920, height: 1080)
                item.preferredPeakBitRate = 0
            }
        }
    }
}
