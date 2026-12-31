import Foundation
import CoreGraphics

@main
struct AppIntelligenceAndToastTests {
    static func main() throws {
        var passed = 0
        func check(_ condition: Bool, _ message: String) {
            precondition(condition, "FAIL: \(message)")
            passed += 1
        }

        // MARK: - 1. NetworkProfile & AdaptiveResourcePolicy

        check(
            NetworkProfile.resolve(isConnected: false, isCellular: true, isExpensive: true, isConstrained: true) == .offline,
            "Disconnected state always resolves to .offline"
        )
        check(
            NetworkProfile.resolve(isConnected: true, isCellular: false, isExpensive: false, isConstrained: true) == .constrained,
            "Low Data Mode resolves to .constrained even on Wi-Fi"
        )
        check(
            NetworkProfile.resolve(isConnected: true, isCellular: true, isExpensive: false, isConstrained: false) == .cellular,
            "Cellular network resolves to .cellular"
        )
        check(
            NetworkProfile.resolve(isConnected: true, isCellular: false, isExpensive: true, isConstrained: false) == .cellular,
            "Personal Hotspot (expensive) resolves to .cellular"
        )
        check(
            NetworkProfile.resolve(isConnected: true, isCellular: false, isExpensive: false, isConstrained: false) == .wifi,
            "Unconstrained non-expensive connection resolves to .wifi"
        )

        let wifiPolicy = AdaptiveResourcePolicy.evaluate(profile: .wifi, isLowPowerMode: false, userPosterQualityRaw: "high")
        check(!wifiPolicy.effectiveLowQualityPosters, "Wi-Fi keeps high-res posters when user prefers high")
        check(wifiPolicy.allowsBackgroundPrefetch && wifiPolicy.maxPrefetchItems == 10, "Wi-Fi allows full background prefetch")
        check(wifiPolicy.recommendedAutoVideoMaxHeight == nil && wifiPolicy.recommendedAutoPeakBitRate == 0, "Wi-Fi leaves Auto video uncapped")
        check(wifiPolicy.messengerPollIntervalSeconds == 3.5 && wifiPolicy.channelPollEveryNTicks == 3, "Wi-Fi uses responsive messenger polling")

        let cellularPolicy = AdaptiveResourcePolicy.evaluate(profile: .cellular, isLowPowerMode: false, userPosterQualityRaw: "high")
        check(!cellularPolicy.effectiveLowQualityPosters, "Cellular respects user high poster setting unless constrained")
        check(cellularPolicy.allowsBackgroundPrefetch && cellularPolicy.maxPrefetchItems == 4, "Cellular trims background prefetch budget")
        check(cellularPolicy.recommendedAutoVideoMaxHeight == 720 && cellularPolicy.recommendedAutoPeakBitRate == 3_600_000, "Cellular caps Auto playback at 720p / 3.6Mbps")
        check(cellularPolicy.messengerPollIntervalSeconds > wifiPolicy.messengerPollIntervalSeconds, "Cellular polls messenger less aggressively than Wi-Fi")

        let constrainedPolicy = AdaptiveResourcePolicy.evaluate(profile: .constrained, isLowPowerMode: false, userPosterQualityRaw: "high")
        check(constrainedPolicy.effectiveLowQualityPosters, "Low Data Mode automatically switches posters to low resolution")
        check(!constrainedPolicy.allowsBackgroundPrefetch && constrainedPolicy.maxPrefetchItems == 0, "Low Data Mode disables background prefetch")
        check(constrainedPolicy.recommendedAutoVideoMaxHeight == 480 && constrainedPolicy.recommendedAutoPeakBitRate == 1_500_000, "Low Data Mode caps Auto playback at 480p / 1.5Mbps")

        let cellularLowPower = AdaptiveResourcePolicy.evaluate(profile: .cellular, isLowPowerMode: true, userPosterQualityRaw: "high")
        check(!cellularLowPower.allowsBackgroundPrefetch && cellularLowPower.maxPrefetchItems == 0, "Cellular + Low Power disables background prefetch")
        check(cellularLowPower.recommendedAutoVideoMaxHeight == 480, "Cellular + Low Power lowers Auto playback target to 480p")

        let userLowWifi = AdaptiveResourcePolicy.evaluate(profile: .wifi, isLowPowerMode: false, userPosterQualityRaw: "low")
        check(userLowWifi.effectiveLowQualityPosters, "Explicit user low poster preference is always honored")

        // MARK: - 2. UserContextMemory

        let suiteName = "sloosh.intelligence.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        UserContextMemory.save("Сериалы", forKey: UserContextMemory.homeCategoryKey, defaults: defaults)
        check(UserContextMemory.load(forKey: UserContextMemory.homeCategoryKey, defaults: defaults) == "Сериалы", "UserContextMemory persists and restores raw values")
        check(
            UserContextMemory.resolveNonEmptyCategory(saved: "Мульты", fallback: "Все", countInSaved: 0, totalCount: 8) == "Все",
            "Saved empty category safely falls back to .all when other items exist"
        )
        check(
            UserContextMemory.resolveNonEmptyCategory(saved: "Мульты", fallback: "Все", countInSaved: 2, totalCount: 8) == "Мульты",
            "Saved non-empty category is preserved"
        )
        check(
            UserContextMemory.resolveNonEmptyCategory(saved: "Мульты", fallback: "Все", countInSaved: 0, totalCount: 0) == "Мульты",
            "Empty collection does not prematurely override before data exists"
        )

        // MARK: - 3. ToastStyle Inference & Swipe Gesture Math

        check(ToastStyle.infer(icon: "xmark.circle", title: "Ошибка сети") == .error, "xmark/Ошибка infers .error")
        check(ToastStyle.infer(icon: "exclamationmark.triangle.fill", title: "Не удалось загрузить") == .error, "Не удалось prefix infers .error")
        check(ToastStyle.infer(icon: "wifi.slash", title: "Нет подключения к сети") == .warning, "wifi.slash infers .warning")
        check(ToastStyle.infer(icon: "checkmark.circle.fill", title: "Сохранено в Фото") == .success, "checkmark infers .success")
        check(ToastStyle.infer(icon: "doc.on.doc", title: "Скопировано") == .neutral, "neutral icons remain .neutral")

        let upOffset = ToastDismissGesturePolicy.rubberBandOffset(translation: CGSize(width: 0, height: -42))
        check(upOffset.height == -42 && upOffset.width == 0, "Upward swipe tracks finger 1:1 without sideways drift")
        let downOffset = ToastDismissGesturePolicy.rubberBandOffset(translation: CGSize(width: 40, height: 100))
        check(downOffset.height > 0 && downOffset.height < 20 && downOffset.width == 0, "Downward pull applies gentle resistance and ignores horizontal wobble")

        check(ToastDismissGesturePolicy.shouldDismiss(translationY: -30, predictedEndY: -30), "Dragging above -28pt dismisses toast")
        check(ToastDismissGesturePolicy.shouldDismiss(translationY: -10, predictedEndY: -70), "Fast upward flick dismisses toast")
        check(!ToastDismissGesturePolicy.shouldDismiss(translationY: -12, predictedEndY: -20), "Small upward nudge springs back")
        check(ToastDismissGesturePolicy.isTap(translation: CGSize(width: 3, height: 4)), "Small touch counts as tap")
        check(!ToastDismissGesturePolicy.isTap(translation: CGSize(width: 12, height: 0)), "Real drag does not trigger tap action")
        check(ToastDismissGesturePolicy.resumedDuration(remaining: 0.1) == 2.2, "Resumed frozen toast grants minimum reading grace")
        check(ToastDismissGesturePolicy.resumedDuration(remaining: 3.5) == 3.5, "Resumed frozen toast preserves longer remaining time")
        check(
            ToastDismissGesturePolicy.normalizedSwipeOutVelocity(velocityY: -1200, remainingDistance: 200) == 6.0,
            "Fast upward flick preserves finger inertia into exit spring"
        )
        check(
            ToastDismissGesturePolicy.normalizedSwipeOutVelocity(velocityY: 400, remainingDistance: 200) == 0.0,
            "Downward velocity never reverses exit spring"
        )
        check(
            ToastDismissGesturePolicy.normalizedSnapBackVelocity(velocityY: -240, currentOffsetY: 30) == 8.0,
            "Snap-back preserves bounded spring return velocity"
        )

        // MARK: - 3b. ToastMotionState (Live Glass Safe Scale, Parallax & Content Blur)

        let enterStart = ToastMotionState.evaluate(
            appearProgress: 0, dismissProgress: 0, dragOffsetY: 0, offscreenTravel: 240, reduceMotion: false
        )
        check(enterStart.offsetY == -240, "Entrance starts completely above top edge")
        check(enterStart.scale < 0.85, "Entrance starts scaled down before unfurling")
        check(enterStart.contentBlurRadius > 4, "Entrance applies focus blur to inner content only")
        check(enterStart.contentParallaxY > 0, "Entrance shifts content with layered parallax")

        let rest = ToastMotionState.evaluate(
            appearProgress: 1, dismissProgress: 0, dragOffsetY: 0, offscreenTravel: 240, reduceMotion: false
        )
        check(rest == .identity, "Settled notification sits crisp at exact identity transform")

        let draggingUp = ToastMotionState.evaluate(
            appearProgress: 1, dismissProgress: 0, dragOffsetY: -55, offscreenTravel: 240, reduceMotion: false
        )
        check(draggingUp.scale < 1.0 && draggingUp.contentBlurRadius == 0, "Swiping up scales capsule down smoothly while keeping text crisp under finger")
        check(draggingUp.contentParallaxY < 0, "Internal content glides with vertical parallax")

        let dismissEnd = ToastMotionState.evaluate(
            appearProgress: 1, dismissProgress: 1, dragOffsetY: -45, offscreenTravel: 240, reduceMotion: false
        )
        check(dismissEnd.offsetY == -240, "Swipe-up continues smoothly from finger offset to full offscreen edge")
        check(dismissEnd.scale <= 0.78, "Dismissing capsule shrinks smoothly as it tucks upward")
        check(dismissEnd.contentBlurRadius >= 5, "Dismissing capsule softens inner content with upward blur without fading glass")

        let reduceMotionEnd = ToastMotionState.evaluate(
            appearProgress: 1, dismissProgress: 1, dragOffsetY: 0, offscreenTravel: 240, reduceMotion: true
        )
        check(reduceMotionEnd.contentBlurRadius == 0 && reduceMotionEnd.scale == 1.0, "Reduce Motion keeps gentle translation without scale or blur")

        // MARK: - 4. ToastQueuePlanner (Freeze, Dedupe, Messenger Queuing, Priority)

        var planner = ToastQueuePlanner(maxPending: 3)
        let status1 = ToastQueueToken(dedupeKey: "copied", style: .neutral, priority: .normal, duration: 2.0)
        check(planner.enqueue(status1) == .presentNow(status1), "First toast presents immediately")

        let status1Dup = ToastQueueToken(dedupeKey: "copied", style: .neutral, priority: .normal, duration: 3.0)
        if case .refreshActive(let refreshed) = planner.enqueue(status1Dup) {
            check(refreshed.id == status1.id && refreshed.duration == 3.0, "Duplicate dedupeKey refreshes active toast in place")
        } else {
            check(false, "Duplicate dedupeKey should refresh active toast")
        }

        // Freeze protection: holding a toast must NEVER yank it away even for urgent incoming banners
        planner.isFrozen = true
        let urgentMsg = ToastQueueToken(dedupeKey: "dm:1", style: .messenger, priority: .urgent, duration: 4.5)
        check(planner.enqueue(urgentMsg) == .queued, "Frozen active toast is never replaced while held")
        check(planner.active?.id == status1.id && planner.pending.count == 1, "Queued urgent toast waits behind held toast")

        let nextAfterDismiss = planner.dismissActive()
        check(nextAfterDismiss?.dedupeKey == "dm:1" && !planner.isFrozen, "Dismissing held toast advances queue and clears freeze")

        // Sequential Messenger notifications must queue up to 3 instead of overwriting each other
        let dm2 = ToastQueueToken(dedupeKey: "dm:2", style: .messenger, priority: .high, duration: 4.5)
        let dm3 = ToastQueueToken(dedupeKey: "dm:3", style: .messenger, priority: .high, duration: 4.5)
        let dm4 = ToastQueueToken(dedupeKey: "dm:4", style: .messenger, priority: .high, duration: 4.5)
        let dm5 = ToastQueueToken(dedupeKey: "dm:5", style: .messenger, priority: .high, duration: 4.5)
        check(planner.enqueue(dm2) == .queued, "Second messenger toast queues behind active messenger toast")
        check(planner.enqueue(dm3) == .queued, "Third messenger toast queues")
        check(planner.enqueue(dm4) == .queued, "Fourth messenger toast queues")
        check(planner.enqueue(dm5) == .queued, "Fifth messenger toast trims oldest pending to keep maxPending == 3")
        check(planner.pending.map(\.dedupeKey) == ["dm:3", "dm:4", "dm:5"], "Pending queue stays bounded to latest 3 distinct banners")

        // MARK: - 5. Source-Contract Checks (Haptics Centralization & Unified UI Rules)

        let fm = FileManager.default
        let sourcesRoot = URL(fileURLWithPath: "sloosh/Sources")
        let enumerator = fm.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil)!
        var rawHapticViolations: [String] = []
        var forbiddenApiViolations: [String] = []
        while let url = enumerator.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let src = try String(contentsOf: url, encoding: .utf8)
            let name = url.lastPathComponent
            if name != "SlooshHaptics.swift" {
                if src.contains("UIImpactFeedbackGenerator")
                    || src.contains("UINotificationFeedbackGenerator")
                    || src.contains("UISelectionFeedbackGenerator")
                    || src.contains(".sensoryFeedback(") {
                    rawHapticViolations.append(name)
                }
            }
            if src.contains(".ultraThinMaterial") || src.contains("design: .rounded") {
                forbiddenApiViolations.append(name)
            }
        }
        check(rawHapticViolations.isEmpty, "All haptics must route through SlooshHaptics (violations: \(rawHapticViolations))")
        check(forbiddenApiViolations.isEmpty, "Forbidden APIs (.ultraThinMaterial / design: .rounded) must never appear (violations: \(forbiddenApiViolations))")

        let toastSource = try String(contentsOfFile: "sloosh/Sources/UI/Shared/ToastManager.swift", encoding: .utf8)
        check(toastSource.contains("PassthroughToastWindow"), "Toasts render in dedicated passthrough window over sheets and fullscreen player")
        check(toastSource.contains("setInteractionFrozen(true)"), "Touching a toast freezes its auto-dismiss timer immediately")
        check(toastSource.contains("ToastDismissGesturePolicy"), "Toast gesture uses tested swipe/rubber-band policy")
        check(toastSource.contains("showMessengerNotification"), "Messenger banner API is exposed on ToastManager")
        check(!toastSource.contains(".sensoryFeedback(.success"), "ToastManager never plays success haptic on error banners")
        check(!toastSource.contains("strokeBorder"), "ToastManager relies on pure native Liquid Glass without custom borders")
        check(!toastSource.contains("swipeOpacity"), "Swiping toast upward stays opaque and slides physically off-screen")
        check(toastSource.contains(".glassEffect(in: Capsule())"), "Toast notifications use the unified full-width Capsule Liquid Glass pill")
        check(!toastSource.contains("iconTile"), "Leading toast icons must stay clean without square backing tiles")
        check(toastSource.contains("ToastMotionState.evaluate("), "Toast uses tested motion/parallax policy")
        check(toastSource.contains("interpolatingSpring("), "Swipe-out and snap-back springs preserve real finger velocity inertia")
        check(!toastSource.contains("rotation3DEffect("), "Never wrap .glassEffect in rotation3DEffect which breaks live iOS 26 backdrop sampling")

        let emptyStateSource = try String(contentsOfFile: "sloosh/Sources/UI/Shared/AppEmptyStateView.swift", encoding: .utf8)
        check(emptyStateSource.contains("static func networkError("), "Unified offline/error factory exists on AppEmptyStateView")

        let recoverySource = try String(contentsOfFile: "sloosh/Sources/UI/Shared/NetworkRecoveryModifier.swift", encoding: .utf8)
        check(recoverySource.contains("func autoRetryOnReconnect(") && recoverySource.contains("reconnectGeneration"), "Shared reconnect auto-recovery modifier is present")

        let settingsSource = try String(contentsOfFile: "sloosh/Sources/UI/Settings/SettingsView.swift", encoding: .utf8)
        check(settingsSource.contains("SlooshHaptics.settingsKey"), "Settings exposes user toggle for tactile feedback")
        check(settingsSource.contains("SnowfallPolicy.settingsKey"), "Settings exposes user toggle for winter snowfall")

        // MARK: - 6. Winter Snowfall Policy & Shader Clock

        check(SnowfallPolicy.defaultEnabled, "Winter snowfall is enabled by default")
        check(SnowfallPolicy.shouldRender(isEnabled: true, reduceMotion: false, isSuppressedByVideo: false), "Snowfall renders when enabled and active")
        check(!SnowfallPolicy.shouldRender(isEnabled: false, reduceMotion: false, isSuppressedByVideo: false), "Snowfall respects user Settings toggle")
        check(!SnowfallPolicy.shouldRender(isEnabled: true, reduceMotion: true, isSuppressedByVideo: false), "Snowfall hides cleanly under Reduce Motion")
        check(!SnowfallPolicy.shouldRender(isEnabled: true, reduceMotion: false, isSuppressedByVideo: true), "Snowfall hides cleanly during video/Clips playback")
        check(SnowfallPolicy.isAnimationPaused(isEnabled: true, reduceMotion: false, isSceneActive: false, isLowPowerMode: false, isSuppressedByVideo: false), "Snowfall pauses when scene is inactive")
        check(SnowfallPolicy.isAnimationPaused(isEnabled: true, reduceMotion: false, isSceneActive: true, isLowPowerMode: true, isSuppressedByVideo: false), "Snowfall pauses under Low Power Mode")

        var snowClock = SnowfallClock()
        let t0 = Date(timeIntervalSince1970: 1_000)
        snowClock.setRunning(true, at: t0)
        check(abs(snowClock.time(at: t0.addingTimeInterval(4.5)) - 4.5) < 0.001, "Snowfall clock advances smoothly while running")
        snowClock.setRunning(false, at: t0.addingTimeInterval(4.5))
        check(abs(snowClock.time(at: t0.addingTimeInterval(50.0)) - 4.5) < 0.001, "Snowfall clock freezes cleanly while paused")
        snowClock.setRunning(true, at: t0.addingTimeInterval(50.0))
        check(abs(snowClock.time(at: t0.addingTimeInterval(51.5)) - 6.0) < 0.001, "Snowfall clock resumes without catch-up jump")

        let snowfallMetal = try String(contentsOfFile: "sloosh/Sources/UI/Snowfall.metal", encoding: .utf8)
        check(snowfallMetal.contains("[[ stitchable ]] half4 winterSnowfall("), "Metal stitchable snowfall shader is present")

        let contentViewSource = try String(contentsOfFile: "sloosh/Sources/UI/Home/ContentView.swift", encoding: .utf8)
        check(contentViewSource.contains("SnowfallOverlayView("), "ContentView mounts SnowfallOverlayView")
        try SnowfallTests.run(check)

        // MARK: - 7. Player Orientation Lock & Manual Source Selection Contracts

        check(toastSource.contains("AppDelegate.orientationLock"), "ToastOverlayHostingController respects AppDelegate.orientationLock instead of unlocking portrait over fullscreen player")
        check(!toastSource.contains("return .all") && !toastSource.contains("\n        .all\n") && !toastSource.contains("\r\n        .all\r\n"), "ToastOverlayHostingController must never return .all")
        check(toastSource.contains("setVisible(false)"), "PassthroughToastWindow hides itself when no toast is active")

        let appSource = try String(contentsOfFile: "sloosh/Sources/App/slooshApp.swift", encoding: .utf8)
        check(appSource.contains("for child in vc.children"), "AppDelegate.notifyOrientationUpdate propagates orientation updates to child view controllers")
        check(appSource.contains("orientationGeneration"), "AppDelegate guards delayed orientation retries with generation token")

        let playerHostSource = try String(contentsOfFile: "sloosh/Sources/UI/Player/PlayerHostingController.swift", encoding: .utf8)
        check(!playerHostSource.contains("isDismissingOrMinimizing || AppDelegate.orientationLock == .portrait"), "PlayerHostingController reports landscape immediately on normal presentation")
        check(playerHostSource.contains("else if !isDismissingOrMinimizing"), "PlayerHostingController reinforces landscape lock in viewDidAppear")

        let playerSource = try String(contentsOfFile: "sloosh/Sources/UI/Player/PlayerView.swift", encoding: .utf8)
        check(!playerSource.contains("automatic: true"), "PlayerView never switches stream sources automatically behind the user's back")

        // MARK: - 8. Seamless Mini-Player Rotation Morph, Home Filter Icon & Unified Glass Badges

        let morphSource = try String(contentsOfFile: "sloosh/Sources/UI/Player/MiniPlayerMorphTransition.swift", encoding: .utf8)
        check(morphSource.contains("viewWillTransition(to size: CGSize, with coordinator:"), "MiniPlayerMorphTransition hooks UIKit rotation coordinator")
        check(morphSource.contains("counterRotationAngle"), "MiniPlayerMorphTransition counter-rotates video under opaque curtain during system orientation swap")
        check(morphSource.contains("UISpringTimingParameters("), "MiniPlayerMorphTransition uses 120Hz GPU spring physics for corner morph")
        check(morphSource.contains("CATransaction.flush()"), "MiniPlayerMorphTransition flushes counter-rotated starting frame before dispatching minimize spring")
        check(morphSource.contains("guard UIView.areAnimationsEnabled else"), "Minimize spring never executes synchronously while UIView.areAnimationsEnabled is false")
        check(morphSource.contains("private final class MorphCardView: UIView"), "MiniPlayerMorphTransition clips AVPlayerLayer inside a standard UIView for smooth cornerRadius animation")
        check(morphSource.contains("AppDelegate.orientationLock"), "MorphRootViewController follows AppDelegate.orientationLock without forcing premature portrait rotation")
        check(morphSource.contains("recordPortraitSafeArea"), "FloatingMiniPlayerGeometry tracks portrait safe area insets for pixel-exact handoff")

        check(playerHostSource.contains("dismissTopModalWithoutAnimation"), "PlayerHostingController dismisses modal without animation under morph curtain to prevent requestGeometryUpdate rejection")

        let miniViewSource = try String(contentsOfFile: "sloosh/Sources/UI/Player/FloatingMiniPlayerView.swift", encoding: .utf8)
        check(miniViewSource.contains("presenter.present(hc, animated: false)"), "Expanded mini-player presents natively via UIKit animated: false without SwiftUI fullScreenCover slide-up conflict")
        if let closeIdx = miniViewSource.range(of: "\"miniClose\"")?.lowerBound,
           let expandIdx = miniViewSource.range(of: "\"miniExpand\"")?.lowerBound {
            check(closeIdx < expandIdx, "Mini-player places Close (x) on the top-left and Expand on the top-right like system PiP")
        } else {
            check(false, "Expected miniClose and miniExpand buttons in FloatingMiniPlayerView")
        }
        check(!contentViewSource.contains(".fullScreenCover(isPresented: $miniPlayer.isExpandedPresented)"), "ContentView no longer conflicts with native UIKit expanded mini-player presentation")

        let containerSource = try String(contentsOfFile: "sloosh/Sources/UI/Player/PlayerContainerView.swift", encoding: .utf8)
        check(!containerSource.contains("onPrepareMinimize"), "PlayerContainerView launches seamless combined rotate+morph without a 280ms pre-rotation pause")
        check(containerSource.contains("startsWithControlsHidden"), "PlayerContainerView can start cleanly without abrupt HUD flash when expanding from mini-player")
        check(!containerSource.contains("milliseconds(70)"), "PlayerContainerView triggers minimize immediately without a 70ms startup pause")

        check(morphSource.contains("cardView?.shadowView.isHidden = true"), "MiniPlayerMorphTransition suppresses portal shadow before SwiftUI handoff to eliminate shadow blink")

        let gallerySource = try String(contentsOfFile: "sloosh/Sources/UI/Shared/HorizontalGallerySwipeAttachment.swift", encoding: .utf8)
        check(gallerySource.contains("isTransientPhoneLandscape"), "HorizontalGalleryScrollMetrics ignores transient landscape geometry while fullscreen player is active")

        let continueSource = try String(contentsOfFile: "sloosh/Sources/UI/Continue/ContinueView.swift", encoding: .utf8)
        check(continueSource.contains("pageWidth: viewportWidth"), "ContinueView binds gallery width explicitly to preserved portrait viewportWidth")
        check(continueSource.contains(".background {\n            ContinueArtworkView(") || continueSource.contains(".background {\r\n            ContinueArtworkView("), "ContinueWatchingCard places artwork inside .background so fill images cannot widen layout")

        let homeSource = try String(contentsOfFile: "sloosh/Sources/UI/Home/HomeView.swift", encoding: .utf8)
        check(homeSource.contains("MediaCardBadge(style: .upcoming())"), "Home cards use unified MediaCardBadge for upcoming titles")
        check(homeSource.contains("MediaCardBadge(style: .rating("), "Home cards use unified MediaCardBadge for ratings")
        if let sortRange = homeSource.range(of: "arrow.up.arrow.down"),
           let principalRange = homeSource.range(of: "ToolbarItem(placement: .principal)") {
            let sortSlice = String(homeSource[sortRange.lowerBound..<principalRange.lowerBound])
            check(!sortSlice.contains(".glassForeground("), "Home leading sort menu icon keeps full native opacity without dimming")
        } else {
            check(false, "Expected Home leading sort toolbar item")
        }

        let helpersSource = try String(contentsOfFile: "sloosh/Sources/UI/Shared/MediaHelpers.swift", encoding: .utf8)
        check(helpersSource.contains("struct MediaCardBadge: View"), "Unified MediaCardBadge component exists")
        check(helpersSource.contains(".glassEffect(.regular.tint(tintColor), in: shape)"), "MediaCardBadge uses tinted native Liquid Glass for both ratings and upcoming badges")

        print("PASS: \(passed) app intelligence, toast queue, snowfall shader policy, orientation lock, seamless morph, and unified glass badge checks")
    }
}
