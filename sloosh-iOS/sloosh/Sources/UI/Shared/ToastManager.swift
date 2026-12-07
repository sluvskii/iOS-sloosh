import SwiftUI
import UIKit

// MARK: - Данные аватара для баннеров мессенджера

public struct ToastAvatar: Equatable {
    public let source: String?
    public let fallbackText: String
    public let isChannel: Bool
    public let isOnline: Bool

    public init(
        source: String?,
        fallbackText: String,
        isChannel: Bool = false,
        isOnline: Bool = false
    ) {
        self.source = source
        self.fallbackText = fallbackText
        self.isChannel = isChannel
        self.isOnline = isOnline
    }
}

// MARK: - Единая модель всплывающего уведомления

public struct Toast: Identifiable, Equatable {
    public let id: UUID
    public let dedupeKey: String
    public let title: String
    public let subtitle: String?
    public let badgeText: String?
    public let icon: String
    public let iconColor: Color?
    public let avatar: ToastAvatar?
    public let style: ToastStyle
    public let priority: ToastPriority
    public let duration: TimeInterval
    public let actionLabel: String?
    public let action: (() -> Void)?

    public init(
        id: UUID = UUID(),
        dedupeKey: String? = nil,
        title: String,
        subtitle: String? = nil,
        badgeText: String? = nil,
        icon: String = "checkmark.circle.fill",
        iconColor: Color? = nil,
        avatar: ToastAvatar? = nil,
        style: ToastStyle? = nil,
        priority: ToastPriority? = nil,
        duration: TimeInterval = 3.0,
        actionLabel: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.id = id
        self.dedupeKey = dedupeKey ?? "\(title)|\(subtitle ?? "")|\(icon)"
        self.title = title
        self.subtitle = subtitle
        self.badgeText = badgeText
        self.icon = icon
        self.iconColor = iconColor
        self.avatar = avatar

        let resolvedStyle: ToastStyle
        if let style {
            resolvedStyle = style
        } else if avatar != nil {
            resolvedStyle = .messenger
        } else {
            let isRed = iconColor == .red
            let isOrange = iconColor == .orange || iconColor == .yellow
            resolvedStyle = ToastStyle.infer(icon: icon, title: title, isErrorTint: isRed, isWarningTint: isOrange)
        }
        self.style = resolvedStyle

        if let priority {
            self.priority = priority
        } else {
            switch resolvedStyle {
            case .messenger, .error, .warning:
                self.priority = .high
            case .success, .neutral:
                self.priority = .normal
            }
        }
        self.duration = duration
        self.actionLabel = actionLabel
        self.action = action
    }

    public var isCompactPill: Bool {
        avatar == nil
            && (subtitle == nil || subtitle?.isEmpty == true)
            && action == nil
            && actionLabel == nil
            && title.count <= 34
    }

    public static func == (lhs: Toast, rhs: Toast) -> Bool {
        lhs.id == rhs.id
            && lhs.title == rhs.title
            && lhs.subtitle == rhs.subtitle
            && lhs.badgeText == rhs.badgeText
            && lhs.icon == rhs.icon
            && lhs.avatar == rhs.avatar
            && lhs.style == rhs.style
    }
}

// MARK: - Единый менеджер всплывающих уведомлений с очередью и заморозкой таймера

@MainActor
public final class ToastManager: ObservableObject {
    public static let shared = ToastManager()

    @Published public private(set) var currentToast: Toast?
    @Published public private(set) var isInteractionFrozen: Bool = false

    private var planner = ToastQueuePlanner(maxPending: 3)
    private var payloadStore: [UUID: Toast] = [:]
    private var dismissTask: Task<Void, Never>?
    private var activeDeadline: Date?
    private var remainingWhenFrozen: TimeInterval = 0

    private init() {}

    /// Универсальная точка показа уведомлений (полностью обратно совместима со всеми вызовами в приложении).
    public func show(
        title: String,
        subtitle: String? = nil,
        icon: String = "checkmark.circle.fill",
        iconColor: Color? = nil,
        style: ToastStyle? = nil,
        priority: ToastPriority? = nil,
        duration: TimeInterval = 3.0,
        actionLabel: String? = nil,
        action: (() -> Void)? = nil
    ) {
        let toast = Toast(
            title: title,
            subtitle: subtitle,
            icon: icon,
            iconColor: iconColor,
            style: style,
            priority: priority,
            duration: duration,
            actionLabel: actionLabel,
            action: action
        )
        enqueue(toast)
    }

    /// Уведомление из мессенджера (входящее сообщение или новый пост канала) с аватаром и переходом по тапу.
    public func showMessengerNotification(
        dedupeKey: String,
        senderName: String,
        preview: String,
        badgeText: String? = "сейчас",
        avatar: ToastAvatar,
        priority: ToastPriority = .high,
        duration: TimeInterval = 5.2,
        actionLabel: String? = nil,
        action: @escaping () -> Void
    ) {
        let toast = Toast(
            dedupeKey: dedupeKey,
            title: senderName,
            subtitle: preview,
            badgeText: badgeText,
            icon: avatar.isChannel ? "megaphone.fill" : "bubble.left.fill",
            iconColor: nil,
            avatar: avatar,
            style: .messenger,
            priority: priority,
            duration: duration,
            actionLabel: actionLabel,
            action: action
        )
        enqueue(toast)
    }

    /// Единый показ ошибки с автоматической русской локализацией через `UserFacingError`.
    public func showError(
        _ error: Error,
        fallback: String = "Не удалось выполнить операцию",
        actionLabel: String? = nil,
        action: (() -> Void)? = nil
    ) {
        let message = UserFacingError.message(for: error, fallback: fallback)
        show(
            title: message,
            icon: "exclamationmark.triangle.fill",
            iconColor: .red,
            style: .error,
            priority: .high,
            duration: 3.8,
            actionLabel: actionLabel,
            action: action
        )
    }

    private func enqueue(_ toast: Toast) {
        ToastOverlayWindowHost.shared.attachIfNeeded()

        let token = ToastQueueToken(
            id: toast.id,
            dedupeKey: toast.dedupeKey,
            style: toast.style,
            priority: toast.priority,
            duration: toast.duration
        )
        payloadStore[toast.id] = toast

        switch planner.enqueue(token) {
        case .presentNow(let presented):
            present(toast, token: presented, playHaptic: true)

        case .refreshActive(let refreshed):
            // Обновляем контент на месте без резкого пересоздания баннера
            let updated = Toast(
                id: refreshed.id,
                dedupeKey: toast.dedupeKey,
                title: toast.title,
                subtitle: toast.subtitle,
                badgeText: toast.badgeText,
                icon: toast.icon,
                iconColor: toast.iconColor,
                avatar: toast.avatar,
                style: toast.style,
                priority: refreshed.priority,
                duration: toast.duration,
                actionLabel: toast.actionLabel,
                action: toast.action
            )
            payloadStore[refreshed.id] = updated
            currentToast = updated
            if isInteractionFrozen {
                remainingWhenFrozen = max(remainingWhenFrozen, toast.duration)
            } else {
                scheduleDismiss(after: toast.duration, for: refreshed.id)
            }

        case .queued:
            break
        }
    }

    private func present(_ toast: Toast, token: ToastQueueToken, playHaptic: Bool) {
        dismissTask?.cancel()
        isInteractionFrozen = false
        planner.isFrozen = false

        if playHaptic {
            switch toast.style {
            case .messenger:
                SlooshHaptics.incomingMessage()
            case .warning:
                SlooshHaptics.warning()
            case .error:
                SlooshHaptics.error()
            case .neutral, .success:
                break
            }
        }

        withAnimation(.spring(response: 0.36, dampingFraction: 0.80)) {
            self.currentToast = toast
        }

        scheduleDismiss(after: token.duration, for: token.id)
    }

    private func scheduleDismiss(after delay: TimeInterval, for toastId: UUID) {
        dismissTask?.cancel()
        let safeDelay = max(0.6, delay)
        activeDeadline = Date().addingTimeInterval(safeDelay)
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(safeDelay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard !self.isInteractionFrozen, self.currentToast?.id == toastId else { return }
            self.dismissCurrent()
        }
    }

    /// Вызывается в момент касания баннера — мгновенно замораживает автоскрытие.
    public func setInteractionFrozen(_ frozen: Bool) {
        guard let activeId = currentToast?.id else { return }
        if frozen {
            guard !isInteractionFrozen else { return }
            isInteractionFrozen = true
            planner.isFrozen = true
            dismissTask?.cancel()
            dismissTask = nil
            if let deadline = activeDeadline {
                remainingWhenFrozen = max(0, deadline.timeIntervalSinceNow)
            } else {
                remainingWhenFrozen = 2.2
            }
        } else {
            guard isInteractionFrozen else { return }
            isInteractionFrozen = false
            planner.isFrozen = false
            let resumed = ToastDismissGesturePolicy.resumedDuration(remaining: remainingWhenFrozen, minimumGrace: 2.2)
            scheduleDismiss(after: resumed, for: activeId)
        }
    }

    public func dismiss() {
        dismissCurrent()
    }

    private func dismissCurrent() {
        dismissTask?.cancel()
        dismissTask = nil
        activeDeadline = nil
        isInteractionFrozen = false

        if let finishedId = currentToast?.id {
            payloadStore.removeValue(forKey: finishedId)
        }

        let nextToken = planner.dismissActive()

        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
            self.currentToast = nil
        }

        if let nextToken, let nextToast = payloadStore[nextToken.id] {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 220_000_000)
                guard let self, self.currentToast == nil, self.planner.active?.id == nextToken.id else { return }
                self.present(nextToast, token: nextToken, playHaptic: true)
            }
        }
    }
}

// MARK: - Глобальное passthrough-окно поверх всех экранов, шитов и полноэкранного плеера

private final class PassthroughToastWindow: UIWindow {
    var interactiveBannerFrame: CGRect?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let bannerFrame = interactiveBannerFrame,
              bannerFrame.insetBy(dx: -10, dy: -10).contains(point) else {
            return nil
        }
        return super.hitTest(point, with: event)
    }
}

private final class ToastOverlayHostingController: UIHostingController<ToastWindowRootView> {
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        .all
    }
}

@MainActor
public final class ToastOverlayWindowHost {
    public static let shared = ToastOverlayWindowHost()

    private var window: PassthroughToastWindow?
    private weak var attachedScene: UIWindowScene?

    private init() {}

    public func attachIfNeeded() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            return
        }
        if attachedScene === activeScene, window != nil {
            window?.isHidden = false
            return
        }

        let overlayWindow = PassthroughToastWindow(windowScene: activeScene)
        overlayWindow.windowLevel = .normal + 50
        overlayWindow.backgroundColor = .clear

        let rootView = ToastWindowRootView { [weak overlayWindow] frame in
            overlayWindow?.interactiveBannerFrame = frame
        }
        let hosting = ToastOverlayHostingController(rootView: rootView)
        hosting.view.backgroundColor = .clear
        overlayWindow.rootViewController = hosting
        overlayWindow.isHidden = false

        self.window = overlayWindow
        self.attachedScene = activeScene
    }
}

private struct ToastBannerFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

private struct ToastWindowRootView: View {
    @ObservedObject private var manager = ToastManager.shared
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    let onBannerFrameChange: (CGRect?) -> Void

    var body: some View {
        GeometryReader { proxy in
            let isLandscape = proxy.size.width > proxy.size.height
            let topPadding: CGFloat = isLandscape ? 10 : 6

            ZStack(alignment: .top) {
                Color.clear
                    .allowsHitTesting(false)

                if let toast = manager.currentToast {
                    ToastBannerView(toast: toast, isFrozen: manager.isInteractionFrozen)
                        .id(toast.id)
                        .background(
                            GeometryReader { bannerGeo in
                                Color.clear.preference(
                                    key: ToastBannerFrameKey.self,
                                    value: bannerGeo.frame(in: .global)
                                )
                            }
                        )
                        .frame(maxWidth: 420)
                        .padding(.horizontal, 16)
                        .padding(.top, topPadding)
                        .transition(
                            .asymmetric(
                                insertion: .move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.92, anchor: .top)),
                                removal: .move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.94, anchor: .top))
                            )
                        )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .onPreferenceChange(ToastBannerFrameKey.self) { frame in
                if manager.currentToast != nil && frame.width > 1 && frame.height > 1 {
                    onBannerFrameChange(frame)
                } else {
                    onBannerFrameChange(nil)
                }
            }
            .onChange(of: manager.currentToast?.id) { _, newId in
                if newId == nil {
                    onBannerFrameChange(nil)
                }
            }
        }
        .preferredColorScheme(appTheme.colorScheme)
    }
}

// MARK: - Единый адаптивный баннер уведомления (Apple iOS 26 Liquid Glass + заморозка удержанием)

private struct ToastBannerView: View {
    let toast: Toast
    let isFrozen: Bool

    @State private var dragOffset: CGSize = .zero
    @State private var isHolding: Bool = false
    @State private var isDismissingBySwipe: Bool = false

    private var accentColor: Color {
        if let explicit = toast.iconColor {
            return explicit == .white ? Color.primary : explicit
        }
        switch toast.style {
        case .error: return .red
        case .warning: return .orange
        case .success: return .primary
        case .neutral, .messenger: return .primary
        }
    }

    private var swipeOpacity: Double {
        if isDismissingBySwipe { return 0 }
        guard dragOffset.height < 0 else { return 1.0 }
        let progress = min(1.0, Double(-dragOffset.height) / 110.0)
        return max(0.38, 1.0 - progress * 0.62)
    }

    private var interactiveScale: CGFloat {
        if isDismissingBySwipe { return 0.90 }
        if dragOffset.height < -6 {
            let taper = min(0.05, -dragOffset.height / 1600.0)
            return 1.0 - taper
        }
        return isHolding ? 1.016 : 1.0
    }

    var body: some View {
        Group {
            if toast.isCompactPill {
                compactPillContent
            } else {
                richCardContent
            }
        }
        .scaleEffect(interactiveScale)
        .opacity(swipeOpacity)
        .offset(x: dragOffset.width, y: dragOffset.height)
        .animation(.spring(response: 0.28, dampingFraction: 0.78), value: isHolding)
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    guard !isDismissingBySwipe else { return }
                    if !isHolding {
                        isHolding = true
                        ToastManager.shared.setInteractionFrozen(true)
                    }
                    dragOffset = ToastDismissGesturePolicy.rubberBandOffset(translation: value.translation)
                }
                .onEnded { value in
                    guard !isDismissingBySwipe else { return }
                    let translation = value.translation
                    let predictedY = value.predictedEndTranslation.height

                    if ToastDismissGesturePolicy.isTap(translation: translation) {
                        isHolding = false
                        if let action = toast.action {
                            ToastManager.shared.dismiss()
                            action()
                        } else {
                            withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
                                dragOffset = .zero
                            }
                            ToastManager.shared.setInteractionFrozen(false)
                        }
                        return
                    }

                    if ToastDismissGesturePolicy.shouldDismiss(translationY: translation.height, predictedEndY: predictedY) {
                        isHolding = false
                        isDismissingBySwipe = true
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
                            dragOffset = CGSize(width: dragOffset.width * 0.5, height: -140)
                        }
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 140_000_000)
                            ToastManager.shared.dismiss()
                        }
                    } else {
                        isHolding = false
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.76)) {
                            dragOffset = .zero
                        }
                        ToastManager.shared.setInteractionFrozen(false)
                    }
                }
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(toast.action != nil ? .isButton : .isStaticText)
        .accessibilityHint("Смахните вверх, чтобы скрыть")
    }

    // Компактная капсула для коротких статусов («Скопировано», «Качество: 1080p»)
    private var compactPillContent: some View {
        HStack(spacing: 10) {
            Image(systemName: toast.icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(accentColor)
                .contentTransition(.symbolEffect(.replace))

            Text(toast.title)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .contentShape(Capsule())
        .glassEffect(.regular.interactive(), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.22), radius: 16, x: 0, y: 8)
    }

    // Богатая карточка для мессенджера, описаний, ошибок и интерактивных уведомлений
    private var richCardContent: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)

        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                leadingVisual

                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(toast.title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if let badge = toast.badgeText, !badge.isEmpty {
                            Text(badge)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }

                    if let subtitle = toast.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 13.5, weight: .regular))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }

                if let actionLabel = toast.actionLabel, toast.action != nil {
                    Text(actionLabel)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.10), in: Capsule())
                } else if toast.action != nil {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            // Едва заметный индикатор смахивания/удержания
            Capsule()
                .fill(Color.primary.opacity(isFrozen ? 0.34 : 0.18))
                .frame(width: isFrozen ? 34 : 26, height: 3.5)
                .padding(.bottom, 6)
                .animation(.easeOut(duration: 0.18), value: isFrozen)
        }
        .frame(maxWidth: .infinity)
        .contentShape(shape)
        .glassEffect(.regular.interactive(), in: shape)
        .overlay(
            shape
                .strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.24), radius: 18, x: 0, y: 10)
    }

    @ViewBuilder
    private var leadingVisual: some View {
        if let avatar = toast.avatar {
            ZStack(alignment: .bottomTrailing) {
                SlooshAvatarView(
                    avatarSource: avatar.source,
                    fallbackText: avatar.fallbackText,
                    size: 40,
                    isChannel: avatar.isChannel,
                    showOnline: !avatar.isChannel && avatar.isOnline,
                    isOnline: avatar.isOnline
                )

                if avatar.isChannel {
                    Image(systemName: "megaphone.fill")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .frame(width: 16, height: 16)
                        .background(Color(UIColor.secondarySystemGroupedBackground), in: Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                        .offset(x: 2, y: 2)
                }
            }
        } else {
            ZStack {
                Circle()
                    .fill(accentColor.opacity(toast.style == .neutral || toast.style == .success ? 0.12 : 0.18))
                    .frame(width: 36, height: 36)

                Image(systemName: toast.icon)
                    .font(.system(size: 16.5, weight: .semibold))
                    .foregroundStyle(accentColor)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
    }
}

// MARK: - Модификатор подключения (поднимает единое passthrough-окно поверх всего приложения)

struct ToastModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onAppear {
                ToastOverlayWindowHost.shared.attachIfNeeded()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    ToastOverlayWindowHost.shared.attachIfNeeded()
                }
            }
    }
}

public extension View {
    func withToasts() -> some View {
        self.modifier(ToastModifier())
    }
}
