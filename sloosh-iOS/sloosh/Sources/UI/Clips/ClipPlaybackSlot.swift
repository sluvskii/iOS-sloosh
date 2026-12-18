import AVFoundation
import Foundation

/// A slot is either muted and preparing, or attached to the visible card.
/// Its route is never cached together with the short-lived provider URLs.
@MainActor
final class ClipPlaybackSlot {
    let clipID: String
    let quality: String
    let source: MediaStreamSource
    let info: ResolvedClipPlayback
    let route: ClipStreamRoute
    let player: AVPlayer
    let item: AVPlayerItem
    private let created = Date()
    private var readiness: NSKeyValueObservation?
    private var warming = false
    private(set) var preparedTime: Double?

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
        item.preferredForwardBufferDuration = 3
        player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.actionAtItemEnd = .pause
    }

    func matches(_ clip: MovieClip, quality: String) -> Bool {
        clip.id == clipID && self.quality == quality && source == ClipStreamResolver.source
            && item.status != .failed && Date().timeIntervalSince(created) < 120
    }

    func prepare(at seconds: Double) {
        warming = true
        readiness = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.warming, self.readiness != nil, self.item.status == .readyToPlay else { return }
                self.readiness = nil
                let time = CMTime(seconds: seconds, preferredTimescale: 600)
                let finished = await self.player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
                guard self.warming, finished, self.player.currentItem === self.item,
                      self.player.status == .readyToPlay, self.player.rate == 0 else { return }
                self.preparedTime = seconds
                self.player.preroll(atRate: 1) { _ in }
            }
        }
    }

    func activate() {
        warming = false
        readiness = nil
        player.cancelPendingPrerolls()
        item.cancelPendingSeeks()
        item.preferredForwardBufferDuration = 6
        player.isMuted = false
    }

    func discard() {
        warming = false
        readiness = nil
        player.pause()
        player.cancelPendingPrerolls()
        item.cancelPendingSeeks()
        player.replaceCurrentItem(with: nil)
        route.close()
    }
}
