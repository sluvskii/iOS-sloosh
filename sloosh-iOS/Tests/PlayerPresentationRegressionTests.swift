import Foundation
import SwiftUI

@main
struct PlayerPresentationRegressionTests {
    static func main() throws {
        let arcRect = CGRect(origin: .zero, size: CGSize(width: PlaybackArc.diameter, height: PlaybackArc.diameter))
        let outerRadius = PlaybackArc.diameter * (0.39 + 0.115 / 2)
        let arcEnvelope = CGRect(x: arcRect.midX - outerRadius, y: arcRect.midY - outerRadius,
                                 width: outerRadius * 2, height: outerRadius * 2)
        for i in 0...120 {
            let angle = PlaybackArc.rotation(elapsed: Double(i) / 60, reduceMotion: false)
            precondition(angle.isFinite && angle >= 0 && angle < 360)
            let bounds = PlaybackArc(hasArrow: false, rotationDegrees: angle).path(in: arcRect).boundingRect
            // The sweep naturally changes each frame's tight bounding box;
            // it must never move outside the fixed radial envelope.
            precondition(arcEnvelope.insetBy(dx: -0.5, dy: -0.5).contains(bounds))
            precondition(bounds.width > 35 && bounds.height > 35)
        }
        precondition(PlaybackArc.rotation(elapsed: 0.9, reduceMotion: false) == 0)
        precondition(PlaybackArc.rotation(elapsed: 12, reduceMotion: true) == 0)

        let glyphFrame = CGRect(x: 0, y: 0, width: 80, height: 80)
        for i in 0...60 {
            let glyph = PlayPauseGlassShape(progress: CGFloat(i) / 60).path(in: glyphFrame)
            precondition(glyphFrame.contains(glyph.boundingRect))
            precondition(glyph.boundingRect.width > 33 && glyph.boundingRect.height > 40)
        }
        let play = PlayPauseGlassShape(progress: 0).path(in: glyphFrame)
        let pause = PlayPauseGlassShape(progress: 1).path(in: glyphFrame)
        precondition(play.contains(CGPoint(x: 40, y: 40)), "Play remains joined at the split")
        precondition(!pause.contains(CGPoint(x: 40, y: 40)), "Pause has a clear gap between bars")
        precondition(pause.contains(CGPoint(x: 30, y: 40)) && pause.contains(CGPoint(x: 52, y: 40)))
        // Softer Play corners do not change the overall width or the Pause gap.
        precondition(abs(play.boundingRect.width - 41.76) < 0.5)
        for y in [CGFloat(30), 40, 50] {
            precondition(!pause.contains(CGPoint(x: 40, y: y)))
            precondition(pause.contains(CGPoint(x: 29, y: y)) && pause.contains(CGPoint(x: 52, y: y)))
        }

        // Entry/lifecycle wiring, not a simulator UI assertion.
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let resume = try String(contentsOf: root.appendingPathComponent("sloosh/Sources/UI/Continue/ContinueView.swift"), encoding: .utf8)
        let player = try String(contentsOf: root.appendingPathComponent("sloosh/Sources/UI/Player/PlayerView.swift"), encoding: .utf8)
        let bottom = try String(contentsOf: root.appendingPathComponent("sloosh/Sources/UI/Player/Controls/BottomRowView.swift"), encoding: .utf8)
        let hud = try String(contentsOf: root.appendingPathComponent("sloosh/Sources/UI/Player/Controls/PlayerControlsView.swift"), encoding: .utf8)
        let center = try String(contentsOf: root.appendingPathComponent("sloosh/Sources/UI/Player/Controls/CenterControlsView.swift"), encoding: .utf8)
        let container = try String(contentsOf: root.appendingPathComponent("sloosh/Sources/UI/Player/PlayerContainerView.swift"), encoding: .utf8)
        let cover = resume.components(separatedBy: ".fullScreenCover(item: $viewModel.activePresentation")[1]
            .components(separatedBy: "private func validateSavedCategoryIfNeeded")[0]
        precondition(cover.contains("PlayerView(") && !cover.contains("ProgressView("))
        precondition(player.contains(".task(id: viewModel.initialResolutionAttempt)") &&
                     player.contains("guard !Task.isCancelled, viewModel.canFinishInitialResolution"))
        // Restore the original native capsule, not a detached replacement.
        precondition(bottom.contains(".glassEffect(.regular.interactive(), in: .capsule)") &&
                     hud.contains(".glassEffectID(\"bottomActions\", in: bottomGlassNS)"))
        precondition(!bottom.contains("measurementOnly") &&
                     !bottom.contains(".strokeBorder(") && !bottom.contains(".background("))
        // One real menu row in the same HUD layout/animation as its siblings.
        // Never feed animated proxy bounds back into a second adaptive menu.
        precondition(hud.components(separatedBy: "BottomRowView(").count == 2 &&
                     !hud.contains("RightMenusBounds") &&
                     !hud.contains(".overlayPreferenceValue(") &&
                     !hud.contains("measurementOnly"))
        // Density selection keeps the original full / compact / minimal rules.
        precondition(BottomMenuDensity.bestFit(full: 230, compact: 198, availableWidth: nil) == .full)
        precondition(BottomMenuDensity.bestFit(full: 230, compact: 198, availableWidth: 230) == .full)
        precondition(BottomMenuDensity.bestFit(full: 230, compact: 198, availableWidth: 229.9) == .compact)
        precondition(BottomMenuDensity.bestFit(full: 230, compact: 198, availableWidth: 198) == .compact)
        precondition(BottomMenuDensity.bestFit(full: 230, compact: 198, availableWidth: 197.9) == .minimal)
        precondition(BottomMenuDensity.bestFit(full: 230, compact: 198, availableWidth: 0) == .minimal)
        let defaultSource = BottomMenuBadges(full: "Осн", compact: nil, minimal: nil)
        let backupSource = BottomMenuBadges(full: "Рез", compact: "Рез", minimal: nil)
        let normalSpeed = BottomMenuBadges(full: "1.0x", compact: nil, minimal: nil)
        let customSpeed = BottomMenuBadges(full: "1.5x", compact: "1.5x", minimal: "1.5x")
        let quality = BottomMenuBadges(full: "1080p", compact: "1080p", minimal: "1080p")
        let subtitlesOff = BottomMenuBadges(full: "Выкл", compact: nil, minimal: nil)
        let subtitlesOn = BottomMenuBadges(full: "EN", compact: "EN", minimal: "EN")
        for badges in [defaultSource, normalSpeed, subtitlesOff] {
            precondition(badges.compactWidth(fullWidth: 65, minimalWidth: 38) == 38)
        }
        precondition(backupSource.compactWidth(fullWidth: 65, minimalWidth: 38) == 62)
        for badges in [customSpeed, quality, subtitlesOn] {
            precondition(badges.compactWidth(fullWidth: 65, minimalWidth: 60) == 62)
            precondition(badges[.minimal] == badges[.full])
        }
        // Only labels adapt. One native presenter and the original style per action.
        let bottomBody = bottom.components(separatedBy: "var body: some View {")[1]
            .components(separatedBy: "// MARK: - Единый шаблон кнопки")[0]
        precondition(bottomBody.contains("BottomMenuDensityLayout {") &&
                     !bottomBody.contains("ViewThatFits") &&
                     !bottom.contains("controlsRow(density:"))
        for action in ["sourceMenu()", "speedMenu()", "qualityMenu()", "subtitlesMenu()"] {
            precondition(bottomBody.components(separatedBy: action).count == 2)
        }
        precondition(bottom.components(separatedBy: "ViewThatFits(in: .horizontal)").count == 2)
        let adaptiveLabel = bottom.components(separatedBy: "private func adaptiveControlLabel(")[1]
            .components(separatedBy: "// MARK: - Источник")[0]
        precondition(adaptiveLabel.contains("ViewThatFits(in: .horizontal)") &&
                     adaptiveLabel.contains("label(.full)") &&
                     adaptiveLabel.contains("label(.compact)") &&
                     adaptiveLabel.contains("label(.minimal)") &&
                     !adaptiveLabel.contains("return Menu"))
        precondition(bottom.components(separatedBy: ".layoutValue(key: BottomMenuBadgesKey.self, value: badges)").count == 5 &&
                     bottom.components(separatedBy: ".buttonStyle(.glassPress)").count == 5 &&
                     bottom.components(separatedBy: ".menuOrder(.priority)").count == 5)
        precondition(bottom.contains("vm.switchStreamSource(") &&
                     bottom.contains("vm.setPlaybackRate(") &&
                     bottom.contains("vm.changeQuality(") &&
                     bottom.contains("vm.setSubtitle(") &&
                     bottom.contains("Picker(\"Размер\""))
        precondition(!hud.contains("CenterControlsView(") && container.contains("CenterControlsView("))
        precondition(!container.contains("PlaybackBufferingIndicator()") && center.contains("ZStack(alignment: .center)") &&
                     center.contains("PlaybackBufferingIndicator()"))
        precondition(container.contains(".regular.tint(Color.white.opacity(direction == nil ? 0.12 : 0.22))"))
        precondition(center.components(separatedBy: ".regular.tint(Color.white.opacity(0.12)).interactive(!reduceMotion)").count == 3)
        print("PASS: fixed spinner envelope, Play/Pause morph, Continue cover and control wiring")
    }
}
