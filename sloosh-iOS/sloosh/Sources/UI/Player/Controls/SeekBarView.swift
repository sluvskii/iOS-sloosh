import SwiftUI

// MARK: - Seek Bar с нативным Liquid Glass (iOS 26)

struct SeekBarView: View {
    let vm: PlayerViewModel
    @ObservedObject var timeTracker: PlayerTimeTracker
    @Binding var isInteracting: Bool
    var onInteraction: (() -> Void)? = nil
    @State private var isDragging = false
    @State private var dragProgress: Double = 0
    @State private var isHStackScrubbing = false
    @State private var screenScrubInitialTime: Double = 0
    @State private var scrubStartLocationX: CGFloat = 0
    @State private var sliderWidth: CGFloat = 260
    @State private var sliderOriginX: CGFloat = 56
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

    private var progress: Double {
        guard timeTracker.currentDuration > 0 else { return 0 }
        if let scrub = timeTracker.screenScrubTime { return scrub / timeTracker.currentDuration }
        return isDragging ? dragProgress : (timeTracker.currentTime / timeTracker.currentDuration)
    }

    private var displayTime: Double {
        if let scrub = timeTracker.screenScrubTime { return scrub }
        return isDragging ? (dragProgress * timeTracker.currentDuration) : timeTracker.currentTime
    }

    var body: some View {
        sliderBar
    }

    // MARK: - Subviews for compiler optimization

    private var sliderBar: some View {
        HStack(spacing: 12) {
            Text(formatTime(displayTime))
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.92))
                .glassForeground()

            SystemUISliderView(
                value: Binding(
                    get: { progress },
                    set: { dragProgress = $0 }
                ),
                isDragging: $isDragging,
                onSeek: { val in
                    let dur = timeTracker.currentDuration
                    if dur > 0 {
                        dragProgress = val
                        vm.seek(to: val * dur)
                    }
                    onInteraction?()
                }
            )
            .frame(height: 24)
            .colorMultiply(.white.opacity(0.65))
            .blendMode(.plusLighter)
            .background(
                GeometryReader { geo in
                    let frame = geo.frame(in: .named("seekBarCapsule"))
                    Color.clear
                        .onAppear {
                            sliderWidth = frame.width
                            sliderOriginX = frame.minX
                        }
                        .onChange(of: frame) { _, newFrame in
                            sliderWidth = newFrame.width
                            sliderOriginX = newFrame.minX
                        }
                }
            )

            Text(rightTimeText)
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.92))
                .glassForeground()
                .contentTransition(.numericText())
                .animation(.easeInOut(duration: 0.18), value: showEndClockTime)
                .contentShape(Rectangle())
                .onTapGesture {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showEndClockTime.toggle()
                    onInteraction?()
                }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassEffect(.regular.interactive(), in: .capsule)
        .coordinateSpace(name: "seekBarCapsule")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Прогресс воспроизведения")
        .accessibilityValue("\(formatTime(displayTime)) из \(formatTime(timeTracker.currentDuration))")
        .simultaneousGesture(
            DragGesture(minimumDistance: 10)
                .onChanged { value in
                    if isDragging {
                        return
                    }
                    if abs(value.translation.height) > abs(value.translation.width) && !isHStackScrubbing {
                        return
                    }
                    guard timeTracker.currentDuration > 0 else { return }
                    if !isHStackScrubbing {
                        isHStackScrubbing = true
                        screenScrubInitialTime = timeTracker.screenScrubTime ?? timeTracker.currentTime
                        scrubStartLocationX = value.startLocation.x - sliderOriginX
                        isInteracting = true
                    }
                    
                    let trackWidth = max(sliderWidth, 200)
                    let startX = max(1, min(trackWidth - 1, scrubStartLocationX))
                    
                    let thumbX = (screenScrubInitialTime / timeTracker.currentDuration) * Double(trackWidth)
                    let distanceToThumb = abs(Double(startX) - thumbX)
                    
                    let speedFactor = 1.0 + (distanceToThumb / Double(trackWidth)) * 4.0
                    let baseMultiplier = timeTracker.currentDuration / Double(trackWidth)
                    let deltaSeconds = Double(value.translation.width) * baseMultiplier * speedFactor
                    
                    let target = max(0, min(timeTracker.currentDuration, screenScrubInitialTime + deltaSeconds))
                    if timeTracker.screenScrubTime == nil || abs((timeTracker.screenScrubTime ?? 0) - target) >= 0.1 {
                        timeTracker.screenScrubTime = target
                    }
                }
                .onEnded { _ in
                    guard isHStackScrubbing else { return }
                    isHStackScrubbing = false
                    isInteracting = false
                    if let target = timeTracker.screenScrubTime {
                        if timeTracker.currentDuration > 0 {
                            dragProgress = target / timeTracker.currentDuration
                        }
                        vm.seek(to: target)
                        timeTracker.screenScrubTime = nil
                    }
                }
        )
        .onChange(of: isDragging) { _, dragging in
            if dragging { isInteracting = true }
            else if !isHStackScrubbing { isInteracting = false }
        }
        .onDisappear {
            if isDragging || isHStackScrubbing || isInteracting {
                isDragging = false
                isHStackScrubbing = false
                isInteracting = false
            }
            if timeTracker.screenScrubTime != nil {
                timeTracker.screenScrubTime = nil
            }
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, !seconds.isNaN else { return "0:00" }
        let total = Int(seconds)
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

// MARK: - Native UISlider Wrapper

struct SystemUISliderView: UIViewRepresentable {
    @Binding var value: Double
    @Binding var isDragging: Bool
    let onSeek: (Double) -> Void

    func makeUIView(context: Context) -> UISlider {
        let slider = UISlider()
        slider.minimumValue = 0
        slider.maximumValue = 1
        
        // Убираем кружок-ползунок, как в нативном плеере
        slider.setThumbImage(UIImage(), for: .normal)
        
        // В iOS 26 нативный слайдер имеет Liquid Glass эффект на ползунке
        slider.tintColor = .white
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = .white.withAlphaComponent(0.25)
        
        slider.addTarget(context.coordinator, action: #selector(Coordinator.valueChanged(_:)), for: .valueChanged)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.editingDidBegin(_:)), for: .touchDown)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.editingDidEnd(_:)), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        slider.addGestureRecognizer(tap)
        
        return slider
    }

    func updateUIView(_ uiView: UISlider, context: Context) {
        if !context.coordinator.isEditing {
            let nextVal = Float(value)
            if abs(uiView.value - nextVal) > 0.0005 {
                uiView.value = nextVal
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(value: $value, isDragging: $isDragging, onSeek: onSeek)
    }

    class Coordinator: NSObject {
        var value: Binding<Double>
        var isDragging: Binding<Bool>
        let onSeek: (Double) -> Void
        var isEditing = false

        init(value: Binding<Double>, isDragging: Binding<Bool>, onSeek: @escaping (Double) -> Void) {
            self.value = value
            self.isDragging = isDragging
            self.onSeek = onSeek
        }

        @objc func valueChanged(_ sender: UISlider) {
            value.wrappedValue = Double(sender.value)
        }

        @objc func editingDidBegin(_ sender: UISlider) {
            isEditing = true
            isDragging.wrappedValue = true
            value.wrappedValue = Double(sender.value)
        }

        @objc func editingDidEnd(_ sender: UISlider) {
            let target = Double(sender.value)
            value.wrappedValue = target
            isEditing = false
            isDragging.wrappedValue = false
            onSeek(target)
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard !isEditing, let slider = recognizer.view as? UISlider else { return }
            let track = slider.trackRect(forBounds: slider.bounds)
            guard track.width > 0 else { return }
            let point = recognizer.location(in: slider)
            let ratio = Double((point.x - track.minX) / track.width).clamped(to: 0...1)
            slider.setValue(Float(ratio), animated: false)
            value.wrappedValue = ratio
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onSeek(ratio)
        }
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
