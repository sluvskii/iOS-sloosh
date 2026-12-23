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
            .accessibilityAdjustableAction { direction in
                guard !vm.isScrubbingTimeline, vm.player?.currentItem != nil,
                      vm.currentDuration.isFinite, vm.currentDuration > 0 else { return }
                let step: Double
                switch direction {
                case .increment: step = 10
                case .decrement: step = -10
                @unknown default: return
                }
                onScrubBegan()
                vm.seek(to: min(vm.currentDuration, max(0, vm.currentTime + step)), exact: true)
                onInteraction?()
            }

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

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UISlider {
        let slider = UISlider()
        slider.sliderStyle = .thumbless
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = .white.withAlphaComponent(0.25)
        slider.semanticContentAttribute = .playback
        slider.accessibilityLabel = "Прогресс воспроизведения"
        // UIKit tracks and animates the slider. Only the final value is a seek.
        slider.isContinuous = false
        let coordinator = context.coordinator
        slider.addTarget(coordinator, action: #selector(Coordinator.begin(_:event:)), for: .touchDown)
        slider.addTarget(coordinator, action: #selector(Coordinator.preview(_:event:)), for: [.touchDragInside, .touchDragOutside])
        slider.addTarget(coordinator, action: #selector(Coordinator.changed(_:event:)), for: .valueChanged)
        slider.addTarget(coordinator, action: #selector(Coordinator.releaseSlider(_:event:)), for: [.touchUpInside, .touchUpOutside])
        slider.addTarget(coordinator, action: #selector(Coordinator.cancel(_:)), for: .touchCancel)
        return slider
    }

    func updateUIView(_ slider: UISlider, context: Context) {
        let coordinator = context.coordinator
        coordinator.owner = self
        guard coordinator.session == nil, !slider.isTracking else { return }
        let duration = vm.currentDuration
        slider.isEnabled = duration.isFinite && duration > 0 && vm.player?.currentItem != nil
        coordinator.display(displayTime, on: slider)
    }

    static func dismantleUIView(_ slider: UISlider, coordinator: Coordinator) {
        slider.removeTarget(coordinator, action: nil, for: .allEvents)
        coordinator.session = nil
    }

    @MainActor
    final class Coordinator: NSObject {
        var owner: NativePlayerSlider
        var session: PlayerScrubSession?
        private var displayedFraction: Float = 0

        init(_ owner: NativePlayerSlider) { self.owner = owner }

        func display(_ time: Double, on slider: UISlider) {
            displayedFraction = PlayerScrubSession.fraction(time: time, duration: owner.vm.currentDuration)
            slider.setValue(displayedFraction, animated: false)
        }

        // Coordinates only distinguish a drag from an accidental tap. UIKit
        // alone maps finger movement to playback position, including reversal.
        private func touchX(_ event: UIEvent?, on slider: UISlider) -> CGFloat? {
            event?.touches(for: slider)?.first?.location(in: slider).x
        }

        @objc func begin(_ slider: UISlider, event: UIEvent?) {
            guard session == nil, let drag = PlayerScrubSession(
                item: owner.vm.player?.currentItem, duration: owner.vm.currentDuration,
                initialFraction: displayedFraction, touchX: touchX(event, on: slider)
            ) else { return }
            session = drag
            owner.onBegin()
        }

        @objc func preview(_ slider: UISlider, event: UIEvent?) {
            if let time = session?.preview(fraction: slider.value, touchX: touchX(event, on: slider)) {
                owner.onPreview(time)
            }
        }

        @objc func changed(_ slider: UISlider, event: UIEvent?) {
            if session != nil {
                releaseSlider(slider, event: event)
            } else if slider.isEnabled, slider.value != displayedFraction,
                      owner.vm.player?.currentItem != nil,
                      let target = PlayerScrubSession.time(fraction: slider.value, duration: owner.vm.currentDuration) {
                // VoiceOver and keyboard adjustments have no touch sequence.
                owner.onBegin()
                owner.onFinish(target)
                display(target, on: slider)
            }
        }

        @objc func releaseSlider(_ slider: UISlider, event: UIEvent?) {
            // Touch-up also ends an unchanged drag, which can omit valueChanged.
            finish(slider, fraction: slider.value, touchX: touchX(event, on: slider))
        }

        @objc func cancel(_ slider: UISlider) {
            finish(slider, fraction: nil, touchX: nil)
        }

        private func finish(_ slider: UISlider, fraction: Float?, touchX: CGFloat?) {
            guard var drag = session else { return }
            session = nil
            let target = drag.finish(fraction: fraction, touchX: touchX,
                                     item: owner.vm.player?.currentItem, duration: owner.vm.currentDuration)
            owner.onFinish(target)
            display(target ?? owner.vm.currentTime, on: slider)
        }
    }
}
