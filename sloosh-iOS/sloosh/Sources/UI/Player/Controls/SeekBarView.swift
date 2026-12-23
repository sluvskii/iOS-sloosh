import SwiftUI
import AVFoundation

// MARK: - Seek Bar с нативным Liquid Glass (iOS 26)

struct SeekBarView: View {
    let vm: PlayerViewModel
    @ObservedObject var timeTracker: PlayerTimeTracker
    @Binding var isInteracting: Bool
    var onInteraction: (() -> Void)? = nil
    let onScrubBegan: () -> Void
    @State private var preview: Double?
    @State private var showEndClockTime = false

    private static let endClockFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        return df
    }()

    private var rightTimeText: String {
        let remaining = max(0, timeTracker.currentDuration - displayTime)
        if showEndClockTime && timeTracker.currentDuration > 0 {
            let speed = max(Double(vm.playbackRate), 0.25)
            let finishDate = Date().addingTimeInterval(remaining / speed)
            return "до \(Self.endClockFormatter.string(from: finishDate))"
        }
        return "-" + formatTime(remaining)
    }

    private var displayTime: Double {
        preview ?? timeTracker.screenScrubTime ?? timeTracker.currentTime
    }

    var body: some View {
        HStack(spacing: 12) {
            timeLabel(formatTime(displayTime), template: formatTime(timeTracker.currentDuration))

            NativePlayerSlider(
                vm: vm,
                fraction: PlayerScrubSession.fraction(time: displayTime, duration: timeTracker.currentDuration),
                onBegin: {
                    onScrubBegan()
                    vm.isScrubbingTimeline = true
                    isInteracting = true
                },
                onPreview: { preview = $0 },
                onFinish: { target in
                    vm.isScrubbingTimeline = false
                    if let target { vm.seek(to: target, exact: true) }
                    preview = nil
                    isInteracting = false
                    onInteraction?()
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .accessibilityValue("\(formatTime(displayTime)) из \(formatTime(timeTracker.currentDuration))")

            timeLabel(rightTimeText, template: showEndClockTime ? "до 00:00" : "-" + formatTime(timeTracker.currentDuration))
                .contentTransition(.numericText())
                .animation(.easeInOut(duration: 0.18), value: showEndClockTime)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .onTapGesture {
                    showEndClockTime.toggle()
                    onInteraction?()
                }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(showEndClockTime ? "Время окончания" : "Осталось")
                .accessibilityValue(rightTimeText)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 2)
        .glassEffect(.regular, in: .capsule)
        .onDisappear {
            vm.isScrubbingTimeline = false
            preview = nil
            isInteracting = false
        }
    }

    // Keep track bounds stable when crossing 9:59, 59:59 or one hour.
    private func timeLabel(_ value: String, template: String) -> some View {
        Text(template).hidden()
            .overlay { Text(value).fixedSize() }
            .font(.system(size: 13, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.92))
            .glassForeground()
    }

    private func formatTime(_ seconds: Double) -> String {
        guard let total = PlayerTimeSafety.wholeSeconds(seconds) else { return "0:00" }
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        } else {
            return String(format: "%d:%02d", m, s)
        }
    }
}

private struct NativePlayerSlider: UIViewRepresentable {
    let vm: PlayerViewModel
    let fraction: Float
    let onBegin: () -> Void
    let onPreview: (Double) -> Void
    let onFinish: (Double?) -> Void

    func makeUIView(context: Context) -> Track {
        let slider = Track()
        slider.sliderStyle = .thumbless
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = .white.withAlphaComponent(0.25)
        slider.accessibilityLabel = "Прогресс воспроизведения"
        return slider
    }

    func updateUIView(_ slider: Track, context: Context) {
        slider.owner = self
        let duration = vm.currentDuration
        slider.isEnabled = duration.isFinite && duration > 0 && vm.player?.currentItem != nil
        if slider.session == nil && !slider.isTracking {
            slider.setValue(fraction, animated: false)
        }
    }

    static func dismantleUIView(_ slider: Track, coordinator: ()) {
        slider.owner = nil
        slider.session = nil
    }

    final class Track: UISlider {
        var owner: NativePlayerSlider?
        var session: PlayerScrubSession?

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            guard let owner,
                  let drag = PlayerScrubSession(item: owner.vm.player?.currentItem,
                                                duration: owner.vm.currentDuration,
                                                originX: touch.location(in: self).x),
                  super.beginTracking(touch, with: event) else { return false }
            session = drag
            owner.onBegin()
            return true
        }

        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            guard super.continueTracking(touch, with: event) else {
                finish(commit: false)
                return false
            }
            session?.move(x: touch.location(in: self).x, fraction: Double(value))
            if let preview = session?.preview { owner?.onPreview(preview) }
            return true
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            super.endTracking(touch, with: event)
            finish(commit: touch != nil)
        }

        override func cancelTracking(with event: UIEvent?) {
            super.cancelTracking(with: event)
            finish(commit: false)
        }

        private func finish(commit: Bool) {
            guard let owner, var drag = session else { return }
            session = nil
            let target = drag.finish(commit: commit, item: owner.vm.player?.currentItem, duration: owner.vm.currentDuration)
            owner.onFinish(target)
            setValue(PlayerScrubSession.fraction(time: target ?? owner.vm.currentTime,
                                                 duration: owner.vm.currentDuration), animated: false)
        }

        override func accessibilityIncrement() { adjust(by: 10) }
        override func accessibilityDecrement() { adjust(by: -10) }

        private func adjust(by seconds: Double) {
            guard let owner, isEnabled else { return }
            owner.onBegin()
            owner.onFinish(min(owner.vm.currentDuration, max(0, owner.vm.currentTime + seconds)))
        }
    }
}
