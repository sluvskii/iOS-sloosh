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
    @Published public private(set) var isDismissing: Bool = false

    private var planner = ToastQueuePlanner(maxPending: 3)
    private var payloadStore: [UUID: Toast] = [:]
    private var dismissTask: Task<Void, Never>?
    private var dismissFinalizeTask: Task<Void, Never>?
    private var nextQueuedPresentTask: Task<Void, Never>?
    private var activeDeadline: Date?
    private var remainingWhenFrozen: TimeInterval = 0

    private init() {}

    /// Универсальная точка показа уведомлений (обратно совместима со всеми вызовами в приложении).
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

    /// Уведомление из мессенджера (входящее сообщение, пост канала или приглашение) с аватаром и переходом по тапу.
    public func showMessengerNotification(
        dedupeKey: String,
        senderName: String,
        preview: String,
        badgeText: String? = nil,
        avatar: ToastAvatar,
        priority: ToastPriority = .high,
        duration: TimeInterval = 4.8,
        actionLabel: String? = nil,
        action: @escaping () -> Void
    ) {
        let toast = Toast(
            dedupeKey: dedupeKey,
            title: senderName,
            subtitle: preview,
            badgeText: badgeText,
            icon: avatar.isChannel ? "megaphone.fill" : "message.fill",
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

    /// Единый показ локализованной ошибки из любого экрана/репозитория.
    public func showError(
        _ error: Error,
        fallback: String = "Не удалось выполнить действие.",
        actionLabel: String? = nil,
        action: (() -> Void)? = nil
    ) {
        let message = UserFacingError.message(for: error, fallback: fallback)
        let isOfflineUrlError: Bool = {
            guard let urlError = error as? URLError else { return false }
            return urlError.code == .notConnectedToInternet
                || urlError.code == .networkConnectionLost
                || urlError.code == .dataNotAllowed
        }()
        let isOffline = !NetworkMonitor.shared.isConnected || isOfflineUrlError
        show(
            title: isOffline ? "Нет подключения к сети" : "Ошибка",
            subtitle: message,
            icon: isOffline ? "wifi.slash" : "exclamationmark.triangle.fill",
            style: isOffline ? .warning : .error,
            priority: .high,
            duration: 4.2,
            actionLabel: actionLabel,
            action: action
        )
    }

    private func enqueue(_ toast: Toast) {
        ToastOverlayWindowHost.shared.attachIfNeeded()
        nextQueuedPresentTask?.cancel()
        nextQueuedPresentTask = nil

        if isDismissing {
            // Предыдущее уведомление уже улетает вверх — завершаем его уборку сразу, чтобы новое вошло чисто.
            dismissFinalizeTask?.cancel()
            dismissFinalizeTask = nil
            isDismissing = false
            if let oldId = currentToast?.id {
                payloadStore.removeValue(forKey: oldId)
            }
            _ = planner.dismissActive()
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                self.currentToast = nil
            }
        }

        let token = ToastQueueToken(
            id: toast.id,
            dedupeKey: toast.dedupeKey,
            style: toast.style,
            priority: toast.priority,
            duration: toast.duration
        )
        payloadStore[toast.id] = toast

        switch planner.enqueue(token) {
        case .presentNow(let activeToken):
            present(toast, token: activeToken, playHaptic: true)

        case .refreshActive(let refreshed):
            payloadStore.removeValue(forKey: toast.id)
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
        dismissFinalizeTask?.cancel()
        dismissFinalizeTask = nil
        isInteractionFrozen = false
        isDismissing = false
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

        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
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
            guard !self.isInteractionFrozen, !self.isDismissing, self.currentToast?.id == toastId else { return }
            self.beginAnimatedDismiss()
        }
    }

    /// Вызывается в момент касания баннера — мгновенно замораживает автоскрытие.
    public func setInteractionFrozen(_ frozen: Bool) {
        guard !isDismissing, let activeId = currentToast?.id else { return }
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
        beginAnimatedDismiss()
    }

    fileprivate func dismissBySwipe() {
        beginAnimatedDismiss()
    }

    private func beginAnimatedDismiss() {
        guard currentToast != nil, !isDismissing else { return }
        dismissTask?.cancel()
        dismissTask = nil
        activeDeadline = nil
        isInteractionFrozen = false
        isDismissing = true

        dismissFinalizeTask?.cancel()
        dismissFinalizeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self, self.isDismissing else { return }
            self.finalizeDismiss()
        }
    }

    private func finalizeDismiss() {
        dismissFinalizeTask = nil
        isDismissing = false

        if let finishedId = currentToast?.id {
            payloadStore.removeValue(forKey: finishedId)
        }

        let nextToken = planner.dismissActive()

        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            self.currentToast = nil
        }

        if let nextToken, let nextToast = payloadStore[nextToken.id] {
            nextQueuedPresentTask?.cancel()
            nextQueuedPresentTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 110_000_000)
                guard !Task.isCancelled, let self, self.currentToast == nil, self.planner.active?.id == nextToken.id else { return }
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
              bannerFrame.insetBy(dx: -12, dy: -12).contains(point) else {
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

    /// Надёжно берёт реальный верхний safe-area инсет активного окна сцены (Dynamic Island / чёлка / статус-бар),
    /// чтобы во вторичном passthrough-окне баннер НИКОГДА не налезал на Dynamic Island и часы.
    @MainActor
    private static func resolveHardwareSafeTop(isLandscape: Bool) -> CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            return isLandscape ? 0 : 59
        }
        let appWindowTop = scene.windows
            .filter { !($0 is PassthroughToastWindow) && !$0.isHidden }
            .map { $0.safeAreaInsets.top }
            .max() ?? 0
        let statusBarTop = scene.statusBarManager?.statusBarFrame.height ?? 0
        let resolved = max(appWindowTop, statusBarTop)
        if resolved > 0 {
            return resolved
        }
        return isLandscape ? 0 : 59
    }

    var body: some View {
        GeometryReader { proxy in
            let isLandscape = proxy.size.width > proxy.size.height
            let safeTop = max(proxy.safeAreaInsets.top, Self.resolveHardwareSafeTop(isLandscape: isLandscape))
            // Посадка ниже Dynamic Island, статус-бара и верхних капсул навигации (как в оригинальном ToastModifier)
            let topOffset: CGFloat = isLandscape
                ? max(safeTop + 12, 16)
                : (safeTop + 54)
            // Полный уход за верхнюю физическую грань экрана (без прозрачности при смахивании)
            let offscreenTravel: CGFloat = topOffset + 160

            ZStack(alignment: .top) {
                Color.clear
                    .allowsHitTesting(false)

                if let toast = manager.currentToast {
                    ToastBannerView(
                        toast: toast,
                        isDismissing: manager.isDismissing,
                        offscreenTravel: offscreenTravel
                    )
                    .id(toast.id)
                    .background(
                        GeometryReader { bannerGeo in
                            Color.clear.preference(
                                key: ToastBannerFrameKey.self,
                                value: manager.isDismissing ? .zero : bannerGeo.frame(in: .global)
                            )
                        }
                    )
                    .frame(maxWidth: isLandscape ? 460 : 520)
                    .padding(.horizontal, 24)
                    .padding(.top, topOffset)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .onPreferenceChange(ToastBannerFrameKey.self) { frame in
                if manager.currentToast != nil && !manager.isDismissing && frame.width > 1 && frame.height > 1 {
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
            .onChange(of: manager.isDismissing) { _, dismissing in
                if dismissing {
                    onBannerFrameChange(nil)
                }
            }
        }
        .ignoresSafeArea()
        .preferredColorScheme(appTheme.colorScheme)
    }
}

// MARK: - Animatable-драйвер физической кинематики (120fps наклон, параллакс, масштаб и motion-blur)

private struct ToastMotionHost<Content: View>: View, Animatable {
    var appearProgress: Double
    var dismissProgress: Double
    var dragX: CGFloat
    var dragY: CGFloat
    let isHolding: Bool
    let offscreenTravel: CGFloat
    let reduceMotion: Bool
    @ViewBuilder let content: (CGSize) -> Content

    var animatableData: AnimatablePair<
        AnimatablePair<Double, Double>,
        AnimatablePair<CGFloat, CGFloat>
    > {
        get {
            AnimatablePair(
                AnimatablePair(appearProgress, dismissProgress),
                AnimatablePair(dragX, dragY)
            )
        }
        set {
            appearProgress = newValue.first.first
            dismissProgress = newValue.first.second
            dragX = newValue.second.first
            dragY = newValue.second.second
        }
    }

    var body: some View {
        let motion = ToastMotionState.evaluate(
            appearProgress: appearProgress,
            dismissProgress: dismissProgress,
            dragOffset: CGSize(width: dragX, height: dragY),
            isHolding: isHolding,
            offscreenTravel: offscreenTravel,
            reduceMotion: reduceMotion
        )

        content(motion.innerParallax)
            .blur(radius: motion.blurRadius)
            .scaleEffect(motion.scale, anchor: .top)
            .rotation3DEffect(
                .degrees(motion.pitchDegrees),
                axis: (x: 1, y: 0, z: 0),
                anchor: .center,
                perspective: 0.55
            )
            .rotation3DEffect(
                .degrees(motion.yawDegrees),
                axis: (x: 0, y: 1, z: 0),
                perspective: 0.60
            )
            .rotationEffect(.degrees(motion.rollDegrees))
            .offset(x: motion.offsetX, y: motion.offsetY)
    }
}

// MARK: - Единая Liquid Glass капсула уведомлений (канонический вид sloosh + умная физика)

private struct ToastBannerView: View {
    let toast: Toast
    let isDismissing: Bool
    let offscreenTravel: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appearProgress: Double = 0
    @State private var dismissProgress: Double = 0
    @State private var dragOffset: CGSize = .zero
    @State private var isHolding: Bool = false

    private var accentColor: Color {
        if let explicit = toast.iconColor {
            return explicit == .white ? Color.primary : explicit
        }
        switch toast.style {
        case .error: return .red
        case .warning: return .orange
        case .success, .neutral, .messenger: return .primary
        }
    }

    private var subtitleText: String? {
        guard let subtitle = toast.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !subtitle.isEmpty else { return nil }
        return subtitle
    }

    var body: some View {
        ToastMotionHost(
            appearProgress: appearProgress,
            dismissProgress: dismissProgress,
            dragX: dragOffset.width,
            dragY: dragOffset.height,
            isHolding: isHolding,
            offscreenTravel: offscreenTravel,
            reduceMotion: reduceMotion
        ) { innerParallax in
            bannerContent(innerParallax: innerParallax)
        }
        .task(id: toast.id) {
            if reduceMotion {
                appearProgress = 1
                return
            }
            appearProgress = 0
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.48, dampingFraction: 0.76)) {
                appearProgress = 1
            }
        }
        .onChange(of: isDismissing) { _, dismissing in
            guard dismissing else { return }
            isHolding = false
            if reduceMotion {
                dismissProgress = 1
            } else {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                    dismissProgress = 1
                }
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    guard !isDismissing else { return }
                    if !isHolding {
                        isHolding = true
                        ToastManager.shared.setInteractionFrozen(true)
                    }
                    dragOffset = ToastDismissGesturePolicy.rubberBandOffset(translation: value.translation)
                }
                .onEnded { value in
                    guard !isDismissing else { return }
                    let translation = value.translation
                    let predictedY = value.predictedEndTranslation.height

                    if ToastDismissGesturePolicy.isTap(translation: translation), let action = toast.action {
                        isHolding = false
                        ToastManager.shared.dismiss()
                        action()
                        return
                    }

                    if ToastDismissGesturePolicy.shouldDismiss(translationY: translation.height, predictedEndY: predictedY) {
                        isHolding = false
                        ToastManager.shared.dismissBySwipe()
                    } else {
                        isHolding = false
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.72)) {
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

    private func bannerContent(innerParallax: CGSize) -> some View {
        HStack(spacing: 12) {
            leadingVisual
                .offset(x: innerParallax.width * 1.15, y: innerParallax.height * 1.15)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(toast.title)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(subtitleText == nil ? 2 : 1)

                    if let badge = toast.badgeText, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                if let subtitle = subtitleText {
                    Text(subtitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .offset(x: innerParallax.width * 0.72, y: innerParallax.height * 0.72)

            Spacer(minLength: 0)

            if let actionLabel = toast.actionLabel, !actionLabel.isEmpty, toast.action != nil {
                Text(actionLabel)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.12), in: Capsule())
                    .offset(x: innerParallax.width * 0.62, y: innerParallax.height * 0.62)
            } else if toast.action != nil {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .offset(x: innerParallax.width * 0.62, y: innerParallax.height * 0.62)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .clipShape(Capsule())
        .contentShape(Capsule())
        .glassEffect(in: Capsule())
    }

    @ViewBuilder
    private var leadingVisual: some View {
        if let avatar = toast.avatar {
            ZStack(alignment: .bottomTrailing) {
                SlooshAvatarView(
                    avatarSource: avatar.source,
                    fallbackText: avatar.fallbackText,
                    size: 32,
                    isChannel: avatar.isChannel,
                    showOnline: !avatar.isChannel && avatar.isOnline,
                    isOnline: avatar.isOnline
                )

                if avatar.isChannel {
                    Image(systemName: "megaphone.fill")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .frame(width: 14, height: 14)
                        .background(Color(UIColor.secondarySystemGroupedBackground), in: Circle())
                        .offset(x: 2, y: 2)
                }
            }
        } else {
            Image(systemName: toast.icon)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(accentColor)
                .frame(width: 28, height: 28, alignment: .center)
                .contentTransition(.symbolEffect(.replace))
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
