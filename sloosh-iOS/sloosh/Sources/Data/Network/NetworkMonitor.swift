import Foundation
import Network
import Combine
import UIKit

@MainActor
public final class NetworkMonitor: ObservableObject {
    public static let shared = NetworkMonitor()

    @Published public private(set) var isConnected: Bool = true
    @Published public private(set) var isCellular: Bool = false
    @Published public private(set) var isExpensive: Bool = false
    @Published public private(set) var isConstrained: Bool = false
    @Published public private(set) var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published public private(set) var profile: NetworkProfile = .wifi
    /// Инкрементируется при стабильном восстановлении сети (`offline -> online`),
    /// чтобы экраны могли автоматически повторить неудачные загрузки без ручного нажатия.
    @Published public private(set) var reconnectGeneration: Int = 0

    public var adaptivePolicy: AdaptiveResourcePolicy {
        AdaptiveResourcePolicy.evaluate(
            profile: profile,
            isLowPowerMode: isLowPowerMode,
            userPosterQualityRaw: UserDefaults.standard.string(forKey: "posterQuality")
        )
    }

    // Потокобезопасный снимок для фоновых потоков (ImageCache, URLSession и др.)
    private nonisolated static let snapshotLock = NSLock()
    private nonisolated(unsafe) static var _cachedProfile: NetworkProfile = .wifi
    private nonisolated(unsafe) static var _cachedLowPower: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled

    public nonisolated static var currentProfileSnapshot: NetworkProfile {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _cachedProfile
    }

    public nonisolated static var currentAdaptivePolicySnapshot: AdaptiveResourcePolicy {
        snapshotLock.lock()
        let p = _cachedProfile
        let lp = _cachedLowPower
        snapshotLock.unlock()
        return AdaptiveResourcePolicy.evaluate(
            profile: p,
            isLowPowerMode: lp,
            userPosterQualityRaw: UserDefaults.standard.string(forKey: "posterQuality")
        )
    }

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.sloosh.networkmonitor", qos: .utility)
    private var hasReportedInitial = false
    private var confirmedOffline = false
    private var lastInterfaceSignature: String = ""
    private var offlineDebounceTask: Task<Void, Never>?
    private var reconnectDebounceTask: Task<Void, Never>?
    private var powerObserver: NSObjectProtocol?

    private init() {
        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
                self.isLowPowerMode = lowPower
                Self.updateSnapshot(profile: self.profile, lowPower: lowPower)
            }
        }

        monitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            let cellular = path.usesInterfaceType(.cellular)
            let expensive = path.isExpensive
            let constrained = path.isConstrained
            let newProfile = NetworkProfile.resolve(
                isConnected: connected,
                isCellular: cellular,
                isExpensive: expensive,
                isConstrained: constrained
            )
            let interfaceNames = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            let interfaceSignature = "\(newProfile.rawValue)|\(interfaceNames)"

            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasConnected = self.isConnected
                let previousSignature = self.lastInterfaceSignature
                self.isConnected = connected
                self.isCellular = cellular
                self.isExpensive = expensive
                self.isConstrained = constrained
                self.profile = newProfile
                self.lastInterfaceSignature = interfaceSignature
                Self.updateSnapshot(profile: newProfile, lowPower: self.isLowPowerMode)

                if self.hasReportedInitial {
                    if !connected && wasConnected {
                        self.scheduleOfflineNotification()
                    } else if connected && !wasConnected {
                        self.handleReconnection()
                    } else if connected && wasConnected && !previousSignature.isEmpty && previousSignature != interfaceSignature {
                        // Wi-Fi <-> Cellular or VPN toggle: reset host health immediately so previously
                        // cooled-down hosts are retried on the new route without waiting out cooldown.
                        MoviesApi.resetHostHealth()
                    }
                } else {
                    self.hasReportedInitial = true
                    self.confirmedOffline = !connected
                }
            }
        }
        monitor.start(queue: queue)
    }

    private nonisolated static func updateSnapshot(profile: NetworkProfile, lowPower: Bool) {
        snapshotLock.lock()
        _cachedProfile = profile
        _cachedLowPower = lowPower
        snapshotLock.unlock()
    }

    private func scheduleOfflineNotification() {
        reconnectDebounceTask?.cancel()
        offlineDebounceTask?.cancel()
        // Короткая задержка 1.3 с отсекает микрообрывы при переключении Wi-Fi <-> 5G
        offlineDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_300_000_000)
            guard !Task.isCancelled, let self, !self.isConnected else { return }
            self.confirmedOffline = true
            ToastManager.shared.show(
                title: "Нет подключения к сети",
                subtitle: "Показаны сохранённые данные — обновим автоматически",
                icon: "wifi.slash",
                style: .warning,
                duration: 4.5
            )
        }
    }

    private func handleReconnection() {
        offlineDebounceTask?.cancel()
        let wasConfirmedOffline = confirmedOffline
        confirmedOffline = false

        reconnectDebounceTask?.cancel()
        reconnectDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 550_000_000)
            guard !Task.isCancelled, let self, self.isConnected else { return }

            self.reconnectGeneration += 1

            if wasConfirmedOffline {
                let subtitle: String? = self.profile == .constrained
                    ? "Экономия данных активна — подстраиваем качество"
                    : nil
                ToastManager.shared.show(
                    title: "Подключение восстановлено",
                    subtitle: subtitle,
                    icon: self.profile == .cellular ? "antenna.radiowaves.left.and.right" : "wifi",
                    style: .success,
                    duration: 2.6
                )
            }

            Task {
                MoviesApi.resetHostHealth()
                await MoviesApi.shared.loadRemoteConfig()
                await AllohaRepository.shared.warmup()
            }
        }
    }
}
