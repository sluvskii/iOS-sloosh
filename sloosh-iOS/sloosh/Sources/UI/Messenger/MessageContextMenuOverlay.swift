import SwiftUI

// MARK: - Context Menu Action Descriptor

public struct MessageContextAction: Identifiable {
    public let id: String
    public let title: String
    public let systemImage: String
    public let isDestructive: Bool
    public let handler: () -> Void

    public init(
        id: String,
        title: String,
        systemImage: String,
        isDestructive: Bool = false,
        handler: @escaping () -> Void
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.isDestructive = isDestructive
        self.handler = handler
    }
}

// MARK: - Flagship Long-Press Context Menu with Quick Reactions (iOS 26 Liquid Glass)

public struct MessageContextMenuOverlay<BubblePreview: View>: View {
    public let sourceFrame: CGRect
    public let alignTrailing: Bool
    public let myCurrentReaction: String?
    public let actions: [MessageContextAction]
    public let onSelectReaction: (String) -> Void
    public let onDismiss: () -> Void
    @ViewBuilder public let bubblePreview: () -> BubblePreview

    @State private var isPresented: Bool = false
    @State private var isDismissing: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let reactionEmojis = MessengerReactionPolicy.quickEmojis

    public init(
        sourceFrame: CGRect,
        alignTrailing: Bool,
        myCurrentReaction: String?,
        actions: [MessageContextAction],
        onSelectReaction: @escaping (String) -> Void,
        onDismiss: @escaping () -> Void,
        @ViewBuilder bubblePreview: @escaping () -> BubblePreview
    ) {
        self.sourceFrame = sourceFrame
        self.alignTrailing = alignTrailing
        self.myCurrentReaction = myCurrentReaction
        self.actions = actions
        self.onSelectReaction = onSelectReaction
        self.onDismiss = onDismiss
        self.bubblePreview = bubblePreview
    }

    private var horizontalAlignment: HorizontalAlignment {
        alignTrailing ? .trailing : .leading
    }

    private var frameAlignment: Alignment {
        alignTrailing ? .trailing : .leading
    }

    private var scaleAnchor: UnitPoint {
        alignTrailing ? .trailing : .leading
    }

    public var body: some View {
        GeometryReader { proxy in
            let containerSize = proxy.size
            let placement = MessageContextMenuLayout.resolve(
                sourceFrame: sourceFrame,
                containerHeight: containerSize.height,
                safeTop: proxy.safeAreaInsets.top,
                safeBottom: proxy.safeAreaInsets.bottom,
                actionCount: actions.count
            )

            ZStack(alignment: .topLeading) {
                // Dimmed scrim backdrop — tapping anywhere dismisses smoothly
                Rectangle()
                    .fill(Color.black.opacity(colorScheme == .dark ? 0.58 : 0.34))
                    .ignoresSafeArea()
                    .opacity(isPresented ? 1 : 0)
                    .onTapGesture {
                        dismissAnimated()
                    }

                // 1. Floating Liquid Glass Quick-Reaction Bar directly above focused bubble
                quickReactionBar
                    .frame(maxWidth: containerSize.width - 24, alignment: frameAlignment)
                    .padding(.horizontal, 12)
                    .scaleEffect(isPresented ? 1.0 : (reduceMotion ? 1.0 : 0.78), anchor: alignTrailing ? .bottomTrailing : .bottomLeading)
                    .opacity(isPresented ? 1 : 0)
                    .offset(y: placement.reactionBarOriginY + (isPresented ? 0 : (reduceMotion ? 0 : 12)))

                // 2. Elevated Focused Message Bubble
                Group {
                    if placement.isBubbleClippedToMaxHeight {
                        ScrollView(.vertical, showsIndicators: false) {
                            bubblePreview()
                                .allowsHitTesting(false)
                        }
                        .frame(height: placement.bubbleHeight)
                    } else {
                        bubblePreview()
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: containerSize.width - 24, alignment: frameAlignment)
                .padding(.horizontal, 12)
                .scaleEffect(isPresented ? 1.015 : 1.0, anchor: scaleAnchor)
                .shadow(color: Color.black.opacity(0.32), radius: 22, x: 0, y: 10)
                .offset(y: placement.bubbleOriginY)

                // 3. Floating Liquid Glass Action Menu directly below focused bubble
                actionMenuCard
                    .frame(maxWidth: containerSize.width - 24, alignment: frameAlignment)
                    .padding(.horizontal, 12)
                    .scaleEffect(isPresented ? 1.0 : (reduceMotion ? 1.0 : 0.84), anchor: alignTrailing ? .topTrailing : .topLeading)
                    .opacity(isPresented ? 1 : 0)
                    .offset(y: placement.actionMenuOriginY + (isPresented ? 0 : (reduceMotion ? 0 : -10)))
            }
            .frame(width: containerSize.width, height: containerSize.height, alignment: .topLeading)
        }
        .ignoresSafeArea()
        .onAppear {
            if reduceMotion {
                withAnimation(.easeOut(duration: 0.16)) {
                    isPresented = true
                }
            } else {
                withAnimation(.spring(duration: 0.34, bounce: 0.24)) {
                    isPresented = true
                }
            }
        }
    }

    private var quickReactionBar: some View {
        HStack(spacing: 4) {
            ForEach(Array(reactionEmojis.enumerated()), id: \.element) { index, emoji in
                let isSelected = myCurrentReaction == emoji
                Button {
                    dismissAnimated {
                        onSelectReaction(emoji)
                    }
                } label: {
                    Text(emoji)
                        .font(.system(size: 25))
                        .frame(width: 40, height: 40)
                        .background(
                            Circle()
                                .fill(isSelected ? Color.primary.opacity(colorScheme == .dark ? 0.22 : 0.14) : Color.clear)
                        )
                        .scaleEffect(isPresented ? (isSelected ? 1.08 : 1.0) : (reduceMotion ? 1.0 : 0.45))
                        .animation(
                            reduceMotion
                                ? .easeOut(duration: 0.14)
                                : .spring(duration: 0.36, bounce: 0.34).delay(Double(index) * 0.018),
                            value: isPresented
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Реакция \(emoji)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: Capsule())
    }

    private var actionMenuCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                Button {
                    dismissAnimated {
                        action.handler()
                    }
                } label: {
                    HStack(spacing: 12) {
                        Text(action.title)
                            .font(.system(size: 16, weight: .regular))
                            .foregroundStyle(action.isDestructive ? Color.red : Color.primary)
                            .glassForeground(isEnabled: !action.isDestructive)

                        Spacer(minLength: 12)

                        Image(systemName: action.systemImage)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(action.isDestructive ? Color.red : Color.primary)
                            .glassForeground(isEnabled: !action.isDestructive)
                            .frame(width: 22)
                    }
                    .padding(.horizontal, 16)
                    .frame(height: MessageContextMenuLayout.actionRowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if index < actions.count - 1 {
                    Rectangle()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.10))
                        .frame(height: 0.5)
                        .padding(.horizontal, 14)
                }
            }
        }
        .padding(.vertical, 4)
        .frame(width: 236)
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func dismissAnimated(completion: (() -> Void)? = nil) {
        guard !isDismissing else { return }
        isDismissing = true
        if reduceMotion {
            withAnimation(.easeOut(duration: 0.12)) {
                isPresented = false
            }
        } else {
            withAnimation(.spring(duration: 0.22, bounce: 0.05)) {
                isPresented = false
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            onDismiss()
            completion?()
        }
    }
}

// MARK: - Right-to-Left Swipe-to-Reply Modifier (ScrollView & Swipe-Back Safe)

public struct MessageSwipeToReplyModifier: ViewModifier {
    public let isEnabled: Bool
    public let onTriggerReply: () -> Void

    @State private var offsetX: CGFloat = 0
    @State private var didCrossThreshold: Bool = false
    @State private var axisLock: AxisLock = .undecided

    private enum AxisLock {
        case undecided
        case horizontal
        case vertical
    }

    public init(isEnabled: Bool = true, onTriggerReply: @escaping () -> Void) {
        self.isEnabled = isEnabled
        self.onTriggerReply = onTriggerReply
    }

    public func body(content: Content) -> some View {
        let progress = MessengerSwipeReplyPolicy.badgeProgress(offsetX: offsetX)

        ZStack(alignment: .trailing) {
            if progress > 0.02 {
                Image(systemName: "arrowshape.turn.up.left.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .glassForeground()
                    .frame(width: 34, height: 34)
                    .glassEffect(.regular, in: Circle())
                    .scaleEffect(didCrossThreshold ? 1.12 : (0.55 + 0.45 * progress))
                    .opacity(Double(min(1, progress * 1.25)))
                    .padding(.trailing, 14)
                    .animation(.spring(duration: 0.22, bounce: 0.35), value: didCrossThreshold)
                    .allowsHitTesting(false)
            }

            content
                .offset(x: offsetX)
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 14, coordinateSpace: .local)
                .onChanged { value in
                    guard isEnabled else { return }
                    switch axisLock {
                    case .vertical:
                        return
                    case .undecided:
                        if MessengerSwipeReplyPolicy.shouldLockVertical(translation: value.translation) {
                            axisLock = .vertical
                            return
                        }
                        if MessengerSwipeReplyPolicy.shouldLockHorizontal(translation: value.translation) {
                            axisLock = .horizontal
                        } else {
                            return
                        }
                    case .horizontal:
                        break
                    }

                    let damped = MessengerSwipeReplyPolicy.rubberBandOffset(rawTranslationX: value.translation.width)
                    offsetX = damped

                    let crossedNow = (-damped) >= MessengerSwipeReplyPolicy.triggerDistance
                    if crossedNow && !didCrossThreshold {
                        didCrossThreshold = true
                        SlooshHaptics.selection()
                    } else if !crossedNow && didCrossThreshold {
                        didCrossThreshold = false
                    }
                }
                .onEnded { value in
                    let alreadyFiredHaptic = didCrossThreshold
                    let shouldTrigger = axisLock == .horizontal && MessengerSwipeReplyPolicy.shouldTriggerReply(
                        offsetX: offsetX,
                        predictedTranslationX: value.predictedEndTranslation.width
                    )
                    axisLock = .undecided
                    didCrossThreshold = false

                    withAnimation(.spring(duration: 0.34, bounce: 0.24)) {
                        offsetX = 0
                    }

                    if shouldTrigger {
                        if !alreadyFiredHaptic {
                            SlooshHaptics.selection()
                        }
                        onTriggerReply()
                    }
                }
        )
    }
}

public extension View {
    func messageSwipeToReply(isEnabled: Bool = true, onTriggerReply: @escaping () -> Void) -> some View {
        modifier(MessageSwipeToReplyModifier(isEnabled: isEnabled, onTriggerReply: onTriggerReply))
    }
}
