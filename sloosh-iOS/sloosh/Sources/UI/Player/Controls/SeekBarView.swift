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
                displayTime: displayTime,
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
    let displayTime: Double
    let onBegin: () -> Void
    let onPreview: (Double) -> Void
    let onFinish: (Double?) -> Void

    func makeUIView(context: Context) -> Track {
        Track(frame: .zero)
    }

    func updateUIView(_ track: Track, context: Context) {
        track.owner = self
        if track.session == nil { track.display(displayTime) }
    }

    static func dismantleUIView(_ track: Track, coordinator: ()) {
        track.owner = nil
        track.session = nil
    }

    // One pan owns the whole interaction. The thumbless slider renders the
    // value but cannot start a second tracking sequence or seek on a tap.
    final class Track: UIView {
        var owner: NativePlayerSlider?
        var session: PlayerScrubSession?
        private let slider = UISlider()

        override init(frame: CGRect) {
            super.init(frame: frame)
            slider.sliderStyle = .thumbless
            slider.minimumTrackTintColor = .white
            slider.maximumTrackTintColor = .white.withAlphaComponent(0.25)
            slider.isUserInteractionEnabled = false
            slider.isAccessibilityElement = false
            slider.semanticContentAttribute = .playback
            addSubview(slider)

            isAccessibilityElement = true
            accessibilityTraits = .adjustable
            accessibilityLabel = "Прогресс воспроизведения"
            let pan = UIPanGestureRecognizer(target: self, action: #selector(scrub(_:)))
            pan.maximumNumberOfTouches = 1
            addGestureRecognizer(pan)
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            slider.frame = bounds
        }

        func display(_ time: Double) {
            guard let vm = owner?.vm else { return }
            slider.isEnabled = vm.currentDuration.isFinite && vm.currentDuration > 0 && vm.player?.currentItem != nil
            accessibilityTraits = slider.isEnabled ? .adjustable : [.adjustable, .notEnabled]
            slider.setValue(PlayerScrubSession.fraction(time: time, duration: vm.currentDuration), animated: false)
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else {
                return super.gestureRecognizerShouldBegin(gestureRecognizer)
            }
            let delta = pan.translation(in: self)
            let direction = delta == .zero ? pan.velocity(in: self) : delta
            return slider.isEnabled && abs(direction.x) > abs(direction.y)
        }

        @objc private func scrub(_ pan: UIPanGestureRecognizer) {
            guard let owner else { return }
            let vm = owner.vm
            let dx = pan.translation(in: self).x
            switch pan.state {
            case .began:
                guard let drag = PlayerScrubSession(item: vm.player?.currentItem,
                                                   duration: vm.currentDuration,
                                                   startTime: owner.displayTime,
                                                   width: bounds.width) else { return }
                session = drag
                slider.isHighlighted = true
                owner.onBegin()
                fallthrough
            case .changed:
                guard let preview = session?.move(translation: dx) else { return }
                display(preview)
                owner.onPreview(preview)
            case .ended, .cancelled, .failed:
                guard var drag = session else { return }
                session = nil
                slider.isHighlighted = false
                let target = drag.finish(translation: pan.state == .ended ? dx : nil,
                                         item: vm.player?.currentItem, duration: vm.currentDuration)
                if target == nil { AppDiagnostics.shared.log("[PlayerScrub] gesture cancelled or invalidated") }
                owner.onFinish(target)
                display(target ?? vm.currentTime)
            default:
                break
            }
        }

        override func accessibilityIncrement() { adjust(by: 10) }
        override func accessibilityDecrement() { adjust(by: -10) }

        private func adjust(by seconds: Double) {
            guard let owner, slider.isEnabled, session == nil else { return }
            owner.onBegin()
            owner.onFinish(min(owner.vm.currentDuration, max(0, owner.vm.currentTime + seconds)))
        }
    }
}
