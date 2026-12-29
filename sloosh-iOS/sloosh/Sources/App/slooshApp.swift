import SwiftUI
import AVFoundation
import TipKit

class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock = UIInterfaceOrientationMask.portrait
    private static var orientationGeneration: Int = 0
    private static var pendingOrientationWorkItem: DispatchWorkItem?

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        return AppDelegate.orientationLock
    }

    static func lockToLandscape(animated: Bool = true) {
        let apply: @MainActor () -> Void = {
            AppDelegate.pendingOrientationWorkItem?.cancel()
            AppDelegate.pendingOrientationWorkItem = nil
            AppDelegate.orientationGeneration &+= 1
            let generation = AppDelegate.orientationGeneration
            AppDelegate.orientationLock = .landscape

            guard let windowScene = activeWindowScene() else { return }
            let wasLandscape = windowScene.interfaceOrientation.isLandscape
            let performRequest = {
                notifyAllWindows(in: windowScene)
                if wasLandscape {
                    windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { _ in }
                } else {
                    // Мгновенно выводим сцену из портрета (работает с 0мс задержкой даже при включённом замке ориентации),
                    // а после завершения поворота ослабляем маску до .landscape, чтобы работали обе стороны.
                    windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
                }
            }
            if animated {
                performRequest()
            } else {
                UIView.performWithoutAnimation {
                    performRequest()
                }
            }

            guard !wasLandscape else { return }

            let verifyItem = DispatchWorkItem {
                MainActor.assumeIsolated {
                    guard AppDelegate.orientationGeneration == generation,
                          AppDelegate.orientationLock == .landscape,
                          let scene = activeWindowScene() else { return }

                    if !scene.interfaceOrientation.isLandscape {
                        notifyAllWindows(in: scene)
                        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
                    }

                    let relaxItem = DispatchWorkItem {
                        MainActor.assumeIsolated {
                            guard AppDelegate.orientationGeneration == generation,
                                  AppDelegate.orientationLock == .landscape,
                                  let currentScene = activeWindowScene() else { return }
                            notifyAllWindows(in: currentScene)
                            currentScene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { _ in }
                        }
                    }
                    AppDelegate.pendingOrientationWorkItem = relaxItem
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: relaxItem)
                }
            }
            AppDelegate.pendingOrientationWorkItem = verifyItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.20, execute: verifyItem)
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(apply)
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated(apply)
            }
        }
    }

    static func lockToPortrait(animated: Bool = true) {
        let apply: @MainActor () -> Void = {
            if animated && AppDelegate.orientationLock == .portrait && MiniPlayerMorphCoordinator.shared.isMorphing {
                return
            }
            AppDelegate.pendingOrientationWorkItem?.cancel()
            AppDelegate.pendingOrientationWorkItem = nil
            AppDelegate.orientationGeneration &+= 1
            let generation = AppDelegate.orientationGeneration
            AppDelegate.orientationLock = .portrait

            guard let windowScene = activeWindowScene() else { return }
            let performRequest = {
                notifyAllWindows(in: windowScene)
                if windowScene.interfaceOrientation != .portrait {
                    windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
                }
            }
            if animated {
                performRequest()
            } else {
                UIView.performWithoutAnimation {
                    performRequest()
                }
            }

            guard windowScene.interfaceOrientation != .portrait else { return }

            let verifyItem = DispatchWorkItem {
                MainActor.assumeIsolated {
                    guard AppDelegate.orientationGeneration == generation,
                          AppDelegate.orientationLock == .portrait,
                          let scene = activeWindowScene(),
                          scene.interfaceOrientation != .portrait else { return }
                    notifyAllWindows(in: scene)
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
                }
            }
            AppDelegate.pendingOrientationWorkItem = verifyItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: verifyItem)
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(apply)
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated(apply)
            }
        }
    }

    private static func activeWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
    }

    private static func notifyAllWindows(in windowScene: UIWindowScene) {
        for window in windowScene.windows where !window.isHidden {
            notifyOrientationUpdate(from: window.rootViewController)
        }
    }

    private static func notifyOrientationUpdate(from controller: UIViewController?) {
        guard let vc = controller else { return }
        vc.setNeedsUpdateOfSupportedInterfaceOrientations()
        vc.setNeedsStatusBarAppearanceUpdate()
        for child in vc.children {
            notifyOrientationUpdate(from: child)
        }
        if let presented = vc.presentedViewController {
            notifyOrientationUpdate(from: presented)
        }
    }
    
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        if identifier == "com.sloosh.downloads.bg" {
            DownloadManager.shared.backgroundCompletionHandler = completionHandler
        }
    }
}

@main
struct slooshApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @AppStorage("appTheme") private var appTheme: AppTheme = .system
    
    init() {
        // Запускаем скрытый отлов крашей
        AppDiagnostics.shared.startCrashMonitoring()
        AppDiagnostics.shared.markRunning()
        AppDiagnostics.shared.log("App launched")
        
        // Настраиваем кэш для AsyncImage и URLSession
        let memoryCapacity = 50 * 1024 * 1024 // 50 MB
        let diskCapacity = 200 * 1024 * 1024 // 200 MB
        let cache = URLCache(memoryCapacity: memoryCapacity, diskCapacity: diskCapacity, diskPath: "sloosh_image_cache")
        URLCache.shared = cache
        
        // Настраиваем категории аудиосессии, не перехватывая фоновую музыку пользователя при старте
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        } catch {
            print("Failed to set audio session category: \(error)")
        }
        
        // Сбрасываем глобальную настройку озвучки, если там сохранён оригинал/иностранный язык или техническая заглушка
        for globalKey in ["alloha_last_translation_name", "collaps_last_translation_name", "sloosh_last_voiceover_global"] {
            if let savedGlobal = UserDefaults.standard.string(forKey: globalKey),
               isOriginalOrEnglishTranslation(savedGlobal) || isPlaceholderAudioTrackName(savedGlobal) {
                UserDefaults.standard.removeObject(forKey: globalKey)
            }
        }
        
        // Configure TipKit
        if #available(iOS 17.0, *) {
            try? Tips.configure([
                .displayFrequency(.immediate),
                .datastoreLocation(.applicationDefault)
            ])
        }

        // Прогреваем локальный HLS прокси, чтобы система выделила свободный порт до первого клика в плеер
        HlsProxyServer.shared.start(headers: [:], voices: [], subtitles: [], mediaId: "idle")
        
        // Упреждающе подгружаем актуальный адрес бэкенда и авторизованные сервисы,
        // а тяжёлый WebKit-преварм и невидимую на старте ленту Моментов слегка откладываем (~1.2 с),
        // чтобы первые экраны каталога и видимые постеры не конкурировали за CPU и сеть.
        Task { @MainActor in
            async let configLoad: Void = MoviesApi.shared.loadRemoteConfig()
            if AuthRepository.shared.isAuthenticated {
                await Self.warmupAuthenticatedServices()
            }
            await configLoad
            if AuthRepository.shared.isAuthenticated {
                SlooshRealtimeClient.shared.connectIfNeeded()
            }
            try? await Task.sleep(for: .milliseconds(1200))
            SharedWebViewProvider.shared.prewarm()
            if MomentsFeature.isEnabled { await ClipsRepository.shared.fetchFeed() }
        }
    }

    /// Прогрев сервисов, требующих авторизации: пул стрим-токенов, скрейперы, кураторские overrides
    @MainActor
    private static func warmupAuthenticatedServices() async {
        SlooshRealtimeClient.shared.connectIfNeeded()
        await AllohaRepository.shared.warmup()
        await ScraperEngine.shared.warmup()
        await MediaOverridesRepository.shared.fetchOverrides()
    }
    
    @ObservedObject private var diagnostics = AppDiagnostics.shared
    @ObservedObject private var authRepo = AuthRepository.shared
    @State private var showShareSheet = false
    @State private var isSplashActive = true
    @Environment(\.scenePhase) private var scenePhase
    
    var body: some Scene {
        WindowGroup {
            ZStack {
                if !AppDatabase.shared.isPersistent {
                    ContentUnavailableView("Не удалось открыть медиатеку",
                        systemImage: "externaldrive.badge.exclamationmark",
                        description: Text("Данные оставлены на устройстве. Разблокируйте iPhone, проверьте свободное место и заново откройте Sloosh. Не удаляйте приложение."))
                } else if authRepo.isAuthenticated {
                    ContentView()
                        .transition(.opacity)
                } else {
                    CinematicAuthView()
                        .transition(.opacity)
                }
                
                if isSplashActive && AppDatabase.shared.isPersistent {
                    LaunchSplashView(isPresented: $isSplashActive)
                        .transition(.opacity)
                        .zIndex(999)
                }
            }
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: authRepo.isAuthenticated)
                .modelContainer(AppDatabase.shared.container)
                .preferredColorScheme(appTheme.colorScheme)
                .alert("Приложение было закрыто из-за ошибки", isPresented: $diagnostics.hasCrashLog) {
                    Button("Отправить логи") {
                        showShareSheet = true
                    }
                    Button("Игнорировать", role: .cancel) {
                        diagnostics.clearCrashLog()
                    }
                } message: {
                    Text("Мы зафиксировали краш в прошлой сессии. Пожалуйста, отправьте лог разработчику, чтобы мы могли это исправить.")
                }
                .sheet(isPresented: $showShareSheet, onDismiss: {
                    diagnostics.clearCrashLog()
                }) {
                    ShareSheet(items: [diagnostics.getCrashURL()])
                }
                .onOpenURL { url in
                    guard AppDatabase.shared.isPersistent else { return }
                    DeepLinkManager.shared.handleURL(url)
                }
                .onChange(of: authRepo.isAuthenticated) { _, isAuth in
                    if isAuth {
                        SlooshRealtimeClient.shared.connectIfNeeded()
                        UserPresenceService.shared.startHeartbeat()
                        Task { await Self.warmupAuthenticatedServices() }
                    } else {
                        SlooshRealtimeClient.shared.disconnect(permanent: true)
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .background {
                        AppDiagnostics.shared.markGracefulExit()
                        SlooshRealtimeClient.shared.disconnect()
                        UserPresenceService.shared.setOffline()
                        PlaybackProgressStore.shared.scheduleCloudProgressPush(force: true)
                        MessengerRepository.shared.stopConversationsPolling()
                    } else if newPhase == .active {
                        AppDiagnostics.shared.markRunning()
                        MoviesApi.resetHostHealth()
                        if AuthRepository.shared.isAuthenticated {
                            SlooshRealtimeClient.shared.connectIfNeeded()
                        }
                        UserPresenceService.shared.startHeartbeat()
                        PlaybackAnalyticsService.shared.sendSessionHeartbeat()
                        MessengerRepository.shared.startConversationsPolling()
                        Task {
                            await MoviesApi.shared.loadRemoteConfigIfNeeded()
                            await CloudSyncService.shared.syncAllDataAsync()
                            // После входа сцена становится active — догреваем авторизованные сервисы,
                            // если прогрев при старте ещё не выполнялся
                            if AuthRepository.shared.isAuthenticated {
                                await Self.warmupAuthenticatedServices()
                            }
                            if MomentsFeature.isEnabled { await ClipsRepository.shared.fetchFeed() }
                        }
                    }
                }
                .task {
                    UserPresenceService.shared.startHeartbeat()
                    PlaybackAnalyticsService.shared.sendSessionHeartbeat()
                }
        }
    }
}

extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    private static let fullWidthPopGestureName = "sloosh.fullWidthPop"

    override open func viewDidLoad() {
        super.viewDidLoad()

        guard let interactivePopGestureRecognizer = interactivePopGestureRecognizer,
              let targets = interactivePopGestureRecognizer.value(forKey: "targets") as? [NSObject],
              let targetObjc = targets.first,
              let target = targetObjc.value(forKey: "target") else {
            return
        }

        interactivePopGestureRecognizer.isEnabled = false

        let existing = view.gestureRecognizers?.contains { $0.name == Self.fullWidthPopGestureName } ?? false
        guard !existing else { return }

        let fullWidthPanGesture = UIPanGestureRecognizer(target: target, action: Selector(("handleNavigationTransition:")))
        fullWidthPanGesture.name = Self.fullWidthPopGestureName
        fullWidthPanGesture.delegate = self
        view.addGestureRecognizer(fullWidthPanGesture)
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer.name == Self.fullWidthPopGestureName else {
            return true
        }
        guard viewControllers.count > 1,
              presentedViewController == nil,
              transitionCoordinator == nil else {
            return false
        }

        if let topVC = viewControllers.last {
            let typeString = String(describing: type(of: topVC))
            if typeString.contains("DetailsView") {
                return false
            }
        }

        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let velocity = pan.velocity(in: view)
            return velocity.x > 0 && abs(velocity.x) > abs(velocity.y)
        }

        return false
    }
}
