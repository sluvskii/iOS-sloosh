import SwiftUI

/// The home tab can warm one short-lived lookup while the app is in use.
/// This view never creates an AVPlayer, opens a proxy or claims audio focus.
struct ClipLandingPrefetch: View {
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var feed = ClipsRepository.shared
    @ObservedObject private var network = NetworkMonitor.shared
    @ObservedObject private var focus = PlaybackFocus.shared
    @AppStorage("preferredStreamSource") private var source = MediaStreamSource.source1

    private var target: MovieClip? {
        guard phase == .active, !focus.hasMainPlayer, network.profile == .wifi,
              network.isConnected, !network.isLowPowerMode, !network.isConstrained else { return nil }
        let saved = ClipSessionProgressStore.shared.feedID
        return feed.clips.first { $0.id == saved } ?? feed.clips.first
    }

    var body: some View {
        let clip = target
        Color.clear.frame(width: 0, height: 0)
            .task(id: clip.map { $0.id + source.rawValue }) {
                guard let clip else { return }
                // Yield bandwidth to the home posters. The visible card can
                // join this lookup if the user switches tabs while it runs.
                do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
                guard !Task.isCancelled, target?.id == clip.id else { return }
                _ = await ClipStreamResolver.shared.resolveClip(for: clip, source: source)
            }
    }
}
