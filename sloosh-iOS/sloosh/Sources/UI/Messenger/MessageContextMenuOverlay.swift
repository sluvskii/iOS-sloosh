import SwiftUI
import UIKit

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

// MARK: - Retina Full-Color Emoji Cache for Native iOS 26 Context Menu Palette

@MainActor
public enum EmojiPaletteImageCache {
    private static let cache = NSCache<NSString, UIImage>()

    public static func image(for emoji: String, isSelected: Bool, isDark: Bool) -> UIImage {
        let key = "\(emoji)_\(isSelected ? 1 : 0)_\(isDark ? 1 : 0)" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }

        let canvasSide: CGFloat = 30
        let size = CGSize(width: canvasSide, height: canvasSide)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3.0
        format.opaque = false

        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let rendered = renderer.image { ctx in
            if isSelected {
                let circleRect = CGRect(x: 1, y: 1, width: canvasSide - 2, height: canvasSide - 2)
                let fillColor = isDark
                    ? UIColor(white: 1.0, alpha: 0.22)
                    : UIColor(white: 0.0, alpha: 0.12)
                fillColor.setFill()
                ctx.cgContext.fillEllipse(in: circleRect)
            }

            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 21)
            ]
            let attributed = NSAttributedString(string: emoji, attributes: attributes)
            let textSize = attributed.size()
            let drawOrigin = CGPoint(
                x: (canvasSide - textSize.width) * 0.5,
                y: (canvasSide - textSize.height) * 0.5
            )
            attributed.draw(at: drawOrigin)
        }
        .withRenderingMode(.alwaysOriginal)

        cache.setObject(rendered, forKey: key)
        return rendered
    }
}

// MARK: - Native iOS 26 Context Menu with Inline Horizontal Emoji Reaction Palette

public struct MessageReactionPaletteMenu: View {
    public let myCurrentReaction: String?
    public let onSelectReaction: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    public init(
        myCurrentReaction: String?,
        onSelectReaction: @escaping (String) -> Void
    ) {
        self.myCurrentReaction = myCurrentReaction
        self.onSelectReaction = onSelectReaction
    }

    public var body: some View {
        Picker(
            "Реакции",
            selection: Binding<String>(
                get: { "" },
                set: { emoji in
                    guard !emoji.isEmpty else { return }
                    onSelectReaction(emoji)
                }
            )
        ) {
            ForEach(MessengerReactionPolicy.quickEmojis, id: \.self) { emoji in
                let emojiImage = EmojiPaletteImageCache.image(
                    for: emoji,
                    isSelected: myCurrentReaction == emoji,
                    isDark: colorScheme == .dark
                )
                Label {
                    Text(emoji)
                } icon: {
                    Image(uiImage: emojiImage)
                        .renderingMode(.original)
                }
                .tag(emoji)
            }
        }
        .pickerStyle(.palette)
        .paletteSelectionEffect(.custom)
    }
}

public struct NativeMessageContextMenuModifier: ViewModifier {
    public let myCurrentReaction: String?
    public let actions: [MessageContextAction]
    public let previewCornerRadius: CGFloat
    public let onSelectReaction: (String) -> Void

    public init(
        myCurrentReaction: String?,
        actions: [MessageContextAction],
        previewCornerRadius: CGFloat = 20,
        onSelectReaction: @escaping (String) -> Void
    ) {
        self.myCurrentReaction = myCurrentReaction
        self.actions = actions
        self.previewCornerRadius = previewCornerRadius
        self.onSelectReaction = onSelectReaction
    }

    public func body(content: Content) -> some View {
        let regularActions = actions.filter { !$0.isDestructive }
        let destructiveActions = actions.filter { $0.isDestructive }

        content
            .contentShape(
                .contextMenuPreview,
                RoundedRectangle(cornerRadius: previewCornerRadius, style: .continuous)
            )
            .contextMenu {
                MessageReactionPaletteMenu(
                    myCurrentReaction: myCurrentReaction,
                    onSelectReaction: onSelectReaction
                )

                if !regularActions.isEmpty {
                    Divider()
                    ForEach(regularActions) { action in
                        Button {
                            action.handler()
                        } label: {
                            Label(action.title, systemImage: action.systemImage)
                        }
                    }
                }

                if !destructiveActions.isEmpty {
                    Divider()
                    ForEach(destructiveActions) { action in
                        Button(role: .destructive) {
                            action.handler()
                        } label: {
                            Label(action.title, systemImage: action.systemImage)
                        }
                        .tint(.red)
                    }
                }
            }
    }
}

public extension View {
    func nativeMessageContextMenu(
        myCurrentReaction: String?,
        actions: [MessageContextAction],
        previewCornerRadius: CGFloat = 20,
        onSelectReaction: @escaping (String) -> Void
    ) -> some View {
        modifier(
            NativeMessageContextMenuModifier(
                myCurrentReaction: myCurrentReaction,
                actions: actions,
                previewCornerRadius: previewCornerRadius,
                onSelectReaction: onSelectReaction
            )
        )
    }
}

// MARK: - Native UIKit Pan Gesture for ScrollView-Safe Swipe-to-Reply

private struct SwipeToReplyPanGesture: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat) -> Void
    let onCancelled: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(isEnabled: isEnabled)
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.delegate = context.coordinator
        recognizer.maximumNumberOfTouches = 1
        recognizer.cancelsTouchesInView = true
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.isEnabled = isEnabled
        recognizer.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let translationX = recognizer.translation(in: recognizer.view).x
        let velocityX = recognizer.velocity(in: recognizer.view).x

        switch recognizer.state {
        case .began, .changed:
            onChanged(translationX)
        case .ended:
            onEnded(translationX, velocityX)
        case .cancelled, .failed:
            onCancelled()
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled: Bool

        init(isEnabled: Bool) {
            self.isEnabled = isEnabled
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard isEnabled, let pan = gestureRecognizer as? UIPanGestureRecognizer else {
                return false
            }
            let velocity = pan.velocity(in: pan.view)
            let translation = pan.translation(in: pan.view)
            let dx = abs(velocity.x) > 10 ? velocity.x : translation.x
            let dy = abs(velocity.y) > 10 ? velocity.y : translation.y
            return dx < 0 && abs(dx) > abs(dy) * MessengerSwipeReplyPolicy.horizontalDominanceRatio
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }
}

public struct MessageSwipeToReplyModifier: ViewModifier {
    public let isEnabled: Bool
    public let onTriggerReply: () -> Void

    @State private var offsetX: CGFloat = 0
    @State private var didCrossThreshold: Bool = false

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
                    .scaleEffect(didCrossThreshold ? 1.14 : (0.55 + 0.45 * progress))
                    .opacity(Double(min(1, progress * 1.3)))
                    .offset(x: (1 - progress) * 14)
                    .padding(.trailing, 14)
                    .animation(.spring(duration: 0.24, bounce: 0.38), value: didCrossThreshold)
                    .allowsHitTesting(false)
            }

            content
                .offset(x: offsetX)
        }
        .gesture(
            SwipeToReplyPanGesture(
                isEnabled: isEnabled,
                onChanged: { rawX in
                    let damped = MessengerSwipeReplyPolicy.rubberBandOffset(rawTranslationX: rawX)
                    offsetX = damped

                    let crossedNow = (-damped) >= MessengerSwipeReplyPolicy.triggerDistance
                    if crossedNow && !didCrossThreshold {
                        didCrossThreshold = true
                        SlooshHaptics.selection()
                    } else if !crossedNow && didCrossThreshold {
                        didCrossThreshold = false
                    }
                },
                onEnded: { rawX, velocityX in
                    let alreadyFiredHaptic = didCrossThreshold
                    let predictedX = rawX + velocityX * 0.14
                    let shouldTrigger = MessengerSwipeReplyPolicy.shouldTriggerReply(
                        offsetX: offsetX,
                        predictedTranslationX: predictedX
                    )
                    didCrossThreshold = false

                    withAnimation(.spring(duration: 0.36, bounce: 0.22)) {
                        offsetX = 0
                    }

                    if shouldTrigger {
                        if !alreadyFiredHaptic {
                            SlooshHaptics.selection()
                        }
                        onTriggerReply()
                    }
                },
                onCancelled: {
                    didCrossThreshold = false
                    withAnimation(.spring(duration: 0.32, bounce: 0.16)) {
                        offsetX = 0
                    }
                }
            )
        )
    }
}

public extension View {
    func messageSwipeToReply(isEnabled: Bool = true, onTriggerReply: @escaping () -> Void) -> some View {
        modifier(MessageSwipeToReplyModifier(isEnabled: isEnabled, onTriggerReply: onTriggerReply))
    }
}
