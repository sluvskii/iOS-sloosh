import Foundation

/// Fail closed: loading data, receiving a notification or completing a seek is
/// never evidence that a moment screen is actually on screen.
struct ClipPlaybackEligibility {
    var isVisible: Bool
    var isSelected: Bool
    var isSceneActive: Bool
    var isCovered: Bool
    var hasMainPlayer: Bool

    enum Disposition {
        case play, holdFrame, release
    }

    var allowsPlayback: Bool {
        isVisible && isSelected && isSceneActive && !isCovered && !hasMainPlayer
    }

    func disposition(transientInterruption: Bool) -> Disposition {
        if allowsPlayback { return .play }
        guard transientInterruption, isVisible, isSelected, !isCovered, !hasMainPlayer else { return .release }
        return .holdFrame
    }
}

/// Comments are an interactive partial overlay: the same feed/video remains
/// visible above the sheet. Every actual destination or blocking presentation
/// still revokes playback, even when comments are also open.
struct ClipPlaybackCoverage {
    var showsMessenger = false
    var showsDetails = false
    var showsAuthorProfile = false
    var showsMainPlayer = false
    var showsShareSheet = false
    var showsDeleteConfirmation = false
    var showsComments = false

    var blocksPlayback: Bool {
        // Intentionally exclude showsComments. Never use it to bypass visibility,
        // selected-tab, scene activity, main-player focus or another presentation.
        showsMessenger || showsDetails || showsAuthorProfile || showsMainPlayer
            || showsShareSheet || showsDeleteConfirmation
    }
}

/// Invalidate asynchronous work even when the same clip is reopened (an ID check
/// alone cannot distinguish two successive playback sessions of that clip).
struct ClipPlaybackSession {
    private(set) var generation = UUID()
    private(set) var isEnabled = false

    mutating func setEnabled(_ enabled: Bool) {
        if isEnabled != enabled {
            invalidate()
            isEnabled = enabled
        }
    }

    mutating func invalidate() {
        generation = UUID()
    }

    func accepts(_ generation: UUID) -> Bool {
        isEnabled && self.generation == generation
    }
}
