import SwiftUI
import UIKit
import ImageIO
import Combine

private actor ImagePrefetchCoordinator {
    static let shared = ImagePrefetchCoordinator()

    private let maxConcurrent = 2
    private var activeCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withPermit<T: Sendable>(_ operation: @Sendable () async -> T) async -> T {
        await acquire()
        defer { release() }
        return await operation()
    }

    private func acquire() async {
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            activeCount = max(0, activeCount - 1)
        }
    }
}

public final class ImageCache: @unchecked Sendable {
    public static let shared = ImageCache()
    private let cache = NSCache<NSString, UIImage>()

    private final class InFlightLoadEntry: @unchecked Sendable {
        let id: UUID
        let task: Task<UIImage?, Never>
        var waiterCount: Int = 1
        var posterWaiters = 0

        init(id: UUID, task: Task<UIImage?, Never>) {
            self.id = id
            self.task = task
        }
    }

    private final class WaiterReleaseFlag: @unchecked Sendable {
        var didRelease = false
    }

    private let inFlightLock = NSLock()
    private var inFlightLoads: [String: InFlightLoadEntry] = [:]

    private final class PriorityTaskDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let priority: Float
        init(priority: Float) { self.priority = priority }
        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            task.priority = priority
        }
    }

    private static let visiblePriorityDelegate = PriorityTaskDelegate(priority: 0.85)
    private static let prefetchPriorityDelegate = PriorityTaskDelegate(priority: 0.15)

    /// Сеть для картинок: короткий таймаут ожидания ответа, чтобы при блокировке
    /// хостинга постеры не «висели» по минуте (системный таймаут по умолчанию — 60 с).
    /// timeoutIntervalForRequest — это простой между пакетами, поэтому медленная,
    /// но живая загрузка больших кадров не обрывается.
    public static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .useProtocolCachePolicy
        config.urlCache = URLCache.shared
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config)
    }()

    private init() {
        updateMemoryLimit()

        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.clear()
        }

        NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateMemoryLimit()
        }
    }

    private func updateMemoryLimit() {
        // 120 MB in memory (40 MB in Low Power) prevents large backdrops from evicting visible cards during swipes
        let limit = ProcessInfo.processInfo.isLowPowerModeEnabled ? 40 * 1024 * 1024 : 120 * 1024 * 1024
        cache.totalCostLimit = limit
    }

    private static func permitsMemoryCache(_ cachePolicy: URLRequest.CachePolicy) -> Bool {
        cachePolicy == .returnCacheDataElseLoad
            || cachePolicy == .returnCacheDataDontLoad
            || cachePolicy == .useProtocolCachePolicy
    }

    private static func inFlightKey(url: URL, maxPixelSize: CGFloat, cachePolicy: URLRequest.CachePolicy) -> String {
        let policyBucket = cachePolicy == .reloadIgnoringLocalCacheData ? "reload" : "cached"
        return "\(url.absoluteString)|\(Int(maxPixelSize))|\(policyBucket)"
    }
    
    public func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }
    
    public func insertImage(_ image: UIImage, forKey key: String) {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let cost = Int(pixelWidth * pixelHeight * 4)
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    /// Декодирует изображение с ограничением длинной стороны до `maxPixelSize` (по умолчанию 1440px — полные 3x Retina на iPhone),
    /// чтобы 4K-бэкдропы не занимали по 33 МБ RAM и не вытесняли остальные карточки из кэша при свайпах.
    public static func decodeImage(from data: Data, maxPixelSize: CGFloat = 1440) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let widthNum = props[kCGImagePropertyPixelWidth] as? NSNumber,
               let heightNum = props[kCGImagePropertyPixelHeight] as? NSNumber,
               max(CGFloat(widthNum.doubleValue), CGFloat(heightNum.doubleValue)) > maxPixelSize {
                let thumbOptions: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
                ]
                if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
                    let decoded = UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
                    return await decoded.byPreparingForDisplay() ?? decoded
                }
            }
            guard let raw = UIImage(data: data) else { return nil }
            return await raw.byPreparingForDisplay() ?? raw
        }.value
    }
    
    public func removeImage(forKey key: String) {
        cache.removeObject(forKey: key as NSString)
    }
    
    private let failedLock = NSLock()
    private var failures = ImageFailureBackoff()
    private var lastNetworkErrorLogAt: Date = .distantPast

    public func isFailed(url: String) -> Bool {
        failedLock.lock()
        defer { failedLock.unlock() }
        return failures.contains(url)
    }
    public func markFailed(url: String) {
        failedLock.lock()
        defer { failedLock.unlock() }
        failures.insert(url)
    }
    public func logNetworkFailure(host: String, detail: String) {
        let now = Date()
        let shouldLog: Bool = failedLock.withLock {
            if now.timeIntervalSince(lastNetworkErrorLogAt) < 10.0 {
                return false
            }
            lastNetworkErrorLogAt = now
            return true
        }
        guard shouldLog else { return }
        AppDiagnostics.shared.log("[ImageCache] \(detail) host=\(host)")
    }
    public func clear() {
        cache.removeAllObjects()
        Self.clearResolvedUrlMemo()
        failedLock.lock()
        failures.clear()
        failedLock.unlock()
    }

    private static let resolvedUrlLock = NSLock()
    private nonisolated(unsafe) static var resolvedUrlMemo: [String: URL] = [:]

    public static func clearResolvedUrlMemo() {
        resolvedUrlLock.lock()
        resolvedUrlMemo.removeAll(keepingCapacity: true)
        resolvedUrlLock.unlock()
    }

    public static func resolveEffectiveUrl(_ targetUrl: URL?) -> URL? {
        guard let targetUrl else { return nil }
        let activeBase = MoviesApi.activeImagesBaseURL
        let isLowQuality = NetworkMonitor.currentAdaptivePolicySnapshot.effectiveLowQualityPosters
        let memoKey = "\(targetUrl.absoluteString)|\(activeBase)|\(isLowQuality ? "1" : "0")"

        resolvedUrlLock.lock()
        if let cached = resolvedUrlMemo[memoKey] {
            resolvedUrlLock.unlock()
            return cached
        }
        resolvedUrlLock.unlock()

        let rewritten = ImageProxyURLRewriter.rewrite(
            url: targetUrl,
            activeImagesBaseURL: activeBase,
            isLowQuality: isLowQuality
        )
        if let rewritten {
            resolvedUrlLock.lock()
            if resolvedUrlMemo.count >= 512 {
                resolvedUrlMemo.removeAll(keepingCapacity: true)
            }
            resolvedUrlMemo[memoKey] = rewritten
            resolvedUrlLock.unlock()
        }
        return rewritten
    }

    /// Joins an already-running download for `url` without starting a new network request.
    /// Used by dominant-color preloading to reuse the hero backdrop already being fetched.
    public func existingInFlightImage(for url: URL, maxPixelSize: CGFloat = 1440) async -> UIImage? {
        let effectiveUrl = Self.resolveEffectiveUrl(url) ?? url
        let coalescingKey = Self.inFlightKey(url: effectiveUrl, maxPixelSize: maxPixelSize, cachePolicy: .returnCacheDataElseLoad)

        let entry: InFlightLoadEntry? = inFlightLock.withLock {
            guard let existing = inFlightLoads[coalescingKey] else { return nil }
            existing.waiterCount += 1
            return existing
        }

        guard let entry else { return nil }
        return await awaitInFlightEntry(entry, forKey: coalescingKey)
    }

    /// Coalesced image loader shared by `AsyncCachedImage`, UIKit carousels, and background prefetch.
    /// One shared load per URL and size, including any delayed mirror request.
    public func loadImage(
        url: URL,
        resolveEffective: Bool = true,
        cachePolicy: URLRequest.CachePolicy = .returnCacheDataElseLoad,
        maxPixelSize: CGFloat = 1440,
        allowRetry: Bool = true,
        isCatalogPoster: Bool = false,
        storeInMemory: Bool = true
    ) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let effectiveUrl = resolveEffective ? (Self.resolveEffectiveUrl(url) ?? url) : url
        let key = effectiveUrl.absoluteString
        let usesMemory = storeInMemory && Self.permitsMemoryCache(cachePolicy)

        if usesMemory, let cached = image(forKey: key) {
            return cached
        }
        if isFailed(url: key) {
            return nil
        }

        let coalescingKey = Self.inFlightKey(url: effectiveUrl, maxPixelSize: maxPixelSize, cachePolicy: cachePolicy)
        let entry: InFlightLoadEntry = inFlightLock.withLock {
            if let existing = inFlightLoads[coalescingKey] {
                if isCatalogPoster { existing.posterWaiters += 1 }
                existing.waiterCount += 1
                return existing
            }
            let entryId = UUID()
            let task = Task.detached(priority: allowRetry ? .userInitiated : .utility) { [weak self] () -> UIImage? in
                guard let self else { return nil }
                defer {
                    self.inFlightLock.withLock {
                        if self.inFlightLoads[coalescingKey]?.id == entryId {
                            self.inFlightLoads.removeValue(forKey: coalescingKey)
                        }
                    }
                }
                return await self.performSingleLoad(
                    url: effectiveUrl,
                    coalescingKey: coalescingKey,
                    cachePolicy: cachePolicy,
                    maxPixelSize: maxPixelSize,
                    allowRetry: allowRetry,
                    storeInMemory: storeInMemory
                )
            }
            let created = InFlightLoadEntry(id: entryId, task: task)
            created.posterWaiters = isCatalogPoster ? 1 : 0
            inFlightLoads[coalescingKey] = created
            return created
        }

        return await awaitInFlightEntry(entry, forKey: coalescingKey, isCatalogPoster: isCatalogPoster)
    }

    private func awaitInFlightEntry(_ entry: InFlightLoadEntry, forKey coalescingKey: String, isCatalogPoster: Bool = false) async -> UIImage? {
        let releaseFlag = WaiterReleaseFlag()
        let releaseWaiter: @Sendable (Bool) -> Void = { [weak self] cancelled in
            guard let self else { return }
            self.inFlightLock.withLock {
                guard !releaseFlag.didRelease else { return }
                releaseFlag.didRelease = true
                if isCatalogPoster { entry.posterWaiters -= 1 }
                entry.waiterCount -= 1
                if cancelled && entry.waiterCount <= 0 {
                    if self.inFlightLoads[coalescingKey] === entry {
                        self.inFlightLoads.removeValue(forKey: coalescingKey)
                    }
                    entry.task.cancel()
                }
            }
        }

        let result = await withTaskCancellationHandler {
            let value = await entry.task.value
            releaseWaiter(false)
            return value
        } onCancel: {
            releaseWaiter(true)
        }

        guard !Task.isCancelled else { return nil }
        return result
    }

    private func performSingleLoad(
        url: URL,
        coalescingKey: String,
        cachePolicy: URLRequest.CachePolicy,
        maxPixelSize: CGFloat,
        allowRetry: Bool,
        storeInMemory: Bool
    ) async -> UIImage? {
        let key = url.absoluteString
        let usesMemory = storeInMemory && Self.permitsMemoryCache(cachePolicy)
        if usesMemory, let cached = image(forKey: key) {
            return cached
        }
        if isFailed(url: key) {
            return nil
        }

        var primaryRequest = URLRequest(url: url, cachePolicy: cachePolicy)
        primaryRequest.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )

        if cachePolicy == .returnCacheDataElseLoad || cachePolicy == .returnCacheDataDontLoad,
           let cached = URLCache.shared.cachedResponse(for: primaryRequest)
                ?? URLCache.shared.cachedResponse(for: URLRequest(url: url, cachePolicy: cachePolicy)),
           let prepared = await Self.decodeImage(from: cached.data, maxPixelSize: maxPixelSize) {
            guard !Task.isCancelled else { return nil }
            if storeInMemory {
                insertImage(prepared, forKey: key)
            }
            return prepared
        }

        if cachePolicy == .returnCacheDataDontLoad {
            return nil
        }

        let orderedGatewayBases = MoviesApi.orderedImageCandidateBases(primaryImagesBase: MoviesApi.activeImagesBaseURL)
        let knownGatewayHosts = MoviesApi.allKnownGatewayHosts()
        let candidates = ImageProxyURLRewriter.failoverImageURLs(
            for: url,
            orderedGatewayBases: orderedGatewayBases,
            knownGatewayHosts: knownGatewayHosts
        )
        let usesGatewayFailover = candidates.count > 1
        let priorityDelegate = allowRetry ? Self.visiblePriorityDelegate : Self.prefetchPriorityDelegate

        for (candidateIndex, candidateURL) in candidates.enumerated() {
            guard !Task.isCancelled else { return nil }
            let hasNextCandidate = (candidateIndex + 1) < candidates.count
            let candidateOrigin = ImageProxyURLRewriter.originString(for: candidateURL) ?? ""
            let isPrimaryOrigin = candidateOrigin.isEmpty ? true : MoviesApi.isPrimaryGatewayOrigin(candidateOrigin)

            var request = URLRequest(url: candidateURL, cachePolicy: cachePolicy)
            request.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15",
                forHTTPHeaderField: "User-Agent"
            )
            // Primary gateway gets a fast single retry on transient socket resets; secondary fallback mirrors
            // fail fast (4.5s, 1 attempt) so blocked mirrors never stall posters for 12+ seconds.
            request.timeoutInterval = isPrimaryOrigin ? (hasNextCandidate ? 7.0 : 10.0) : 4.5

            if candidateURL != url,
               (cachePolicy == .returnCacheDataElseLoad || cachePolicy == .useProtocolCachePolicy),
               let cached = URLCache.shared.cachedResponse(for: request),
               let prepared = await Self.decodeImage(from: cached.data, maxPixelSize: maxPixelSize) {
                guard !Task.isCancelled else { return nil }
                if storeInMemory {
                    insertImage(prepared, forKey: key)
                }
                return prepared
            }

            let maxAttempts = (allowRetry && (isPrimaryOrigin || !usesGatewayFailover)) ? 2 : 1
            for attempt in 0..<maxAttempts {
                guard !Task.isCancelled else { return nil }
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled else { return nil }
                }
                do {
                    let data: Data
                    let response: URLResponse
                    var mirrorImage: UIImage?
                    if candidateIndex == 0, attempt == 0, isPrimaryOrigin, hasNextCandidate,
                       (!allowRetry || inFlightLock.withLock({ (inFlightLoads[coalescingKey]?.posterWaiters ?? 0) > 0 })),
                       candidateURL.path.hasPrefix("/api/v1/images/tmdb/"),
                       cachePolicy == .returnCacheDataElseLoad {
                        let first = request
                        let alternate = candidates[1]
                        let result: (Data, URLResponse, UIImage?) = try await PosterMirrorLoader.shared.load {
                            let (bytes, reply) = try await Self.session.data(for: first, delegate: priorityDelegate)
                            return (bytes, reply, nil)
                        } mirror: {
                            // A visible cell can join a low-priority prefetch while it is running.
                            let profile = NetworkMonitor.currentProfileSnapshot
                            guard profile.isOnline, profile != .constrained,
                                  self.inFlightLock.withLock({ (self.inFlightLoads[coalescingKey]?.posterWaiters ?? 0) > 0 })
                            else { return nil }
                            var backup = first
                            backup.url = alternate
                            backup.timeoutInterval = 4.5
                            guard let (bytes, reply) = try? await Self.session.data(for: backup, delegate: Self.visiblePriorityDelegate),
                                  (reply as? HTTPURLResponse)?.statusCode == 200,
                                  !Task.isCancelled,
                                  let image = await Self.decodeImage(from: bytes, maxPixelSize: maxPixelSize)
                            else { return nil }
                            return (bytes, reply, image)
                        }
                        (data, response, mirrorImage) = result
                    } else {
                        (data, response) = try await Self.session.data(for: request, delegate: priorityDelegate)
                    }
                    guard !Task.isCancelled else { return nil }
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        // A mirror can lag the typed logo resolver rollout or deny a route.
                        // Don't negatively cache that result until the other gateways have had a chance.
                        if ImageProxyURLRewriter.shouldTryNextBrandLogoGateway(
                            url: url, httpStatus: http.statusCode, hasNextCandidate: hasNextCandidate
                        ) {
                            URLCache.shared.removeCachedResponse(for: request)
                            break
                        }
                        if http.statusCode == 404 {
                            if usesGatewayFailover && !candidateOrigin.isEmpty {
                                MoviesApi.markHostHealthy(candidateOrigin)
                            }
                            URLCache.shared.removeCachedResponse(for: primaryRequest)
                            markFailed(url: key)
                            return nil
                        }
                        if http.statusCode == 400 || http.statusCode == 403 || http.statusCode == 410 {
                            if usesGatewayFailover && !candidateOrigin.isEmpty {
                                MoviesApi.markHostHealthy(candidateOrigin)
                            }
                            URLCache.shared.removeCachedResponse(for: primaryRequest)
                            markFailed(url: key)
                            logNetworkFailure(host: candidateURL.host ?? "unknown", detail: "http_\(http.statusCode)")
                            return nil
                        }
                        if (500...599).contains(http.statusCode), attempt + 1 < maxAttempts {
                            continue
                        }
                        logNetworkFailure(host: candidateURL.host ?? "unknown", detail: "http_\(http.statusCode)")
                        break
                    }
                    let decoded: UIImage?
                    if let mirrorImage {
                        decoded = mirrorImage
                    } else {
                        decoded = await Self.decodeImage(from: data, maxPixelSize: maxPixelSize)
                    }
                    guard let prepared = decoded else {
                        guard !Task.isCancelled else { return nil }
                        if attempt + 1 < maxAttempts {
                            continue
                        }
                        URLCache.shared.removeCachedResponse(for: request)
                        if !hasNextCandidate {
                            markFailed(url: key)
                        }
                        logNetworkFailure(host: candidateURL.host ?? "unknown", detail: "decode_failed")
                        break
                    }
                    guard !Task.isCancelled else { return nil }
                    let loadedOrigin = mirrorImage == nil ? candidateOrigin : ImageProxyURLRewriter.originString(for: candidates[1]) ?? ""
                    if usesGatewayFailover && !loadedOrigin.isEmpty {
                        MoviesApi.markHostHealthy(loadedOrigin)
                    }
                    if storeInMemory {
                        insertImage(prepared, forKey: key)
                    }
                    if cachePolicy != .reloadIgnoringLocalCacheData && data.count <= 4 * 1024 * 1024 {
                        let needsCanonicalWrite = mirrorImage != nil || candidateURL != url
                            || URLCache.shared.cachedResponse(for: primaryRequest) == nil
                        if needsCanonicalWrite {
                            let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "image/jpeg"
                            let isImmutablePath = url.path.contains("/api/v1/images/tmdb/")
                            let maxAge = isImmutablePath ? "31536000, immutable" : "86400"
                            if let canonicalResponse = HTTPURLResponse(
                                url: url,
                                statusCode: (response as? HTTPURLResponse)?.statusCode ?? 200,
                                httpVersion: "HTTP/1.1",
                                headerFields: [
                                    "Content-Type": contentType,
                                    "Cache-Control": "public, max-age=\(maxAge)"
                                ]
                            ) {
                                URLCache.shared.storeCachedResponse(
                                    CachedURLResponse(response: canonicalResponse, data: data),
                                    for: primaryRequest
                                )
                            }
                        }
                    }
                    return prepared
                } catch let urlError as URLError {
                    if urlError.code == .cancelled { return nil }
                    guard !Task.isCancelled else { return nil }
                    if attempt + 1 < maxAttempts,
                       !MoviesApiHostHealthTracker.shouldFailOverImmediately(for: urlError, hasHealthyFallback: hasNextCandidate) {
                        continue
                    }
                    // Only report a host failure after primary exhausts its immediate retry or hits a hard
                    // reachability/timeout error — prevents transient socket blips from cooling down primary.
                    if usesGatewayFailover && !candidateOrigin.isEmpty {
                        MoviesApi.markHostFailed(candidateOrigin, isPrimary: isPrimaryOrigin)
                    }
                    logNetworkFailure(host: candidateURL.host ?? "unknown", detail: "url_err=\(urlError.code.rawValue)")
                    break
                } catch {
                    guard !Task.isCancelled else { return nil }
                    break
                }
            }
        }
        return nil
    }

    @discardableResult
    public static func prefetch(urls: [URL], maxPixelSize: CGFloat = 1440) -> Task<Void, Never>? {
        let policy = NetworkMonitor.currentAdaptivePolicySnapshot
        guard policy.allowsBackgroundPrefetch, policy.maxPrefetchItems > 0 else { return nil }

        var seen = Set<String>()
        var resolvedUrls: [URL] = []
        resolvedUrls.reserveCapacity(min(urls.count, policy.maxPrefetchItems))

        for rawUrl in urls {
            if resolvedUrls.count >= policy.maxPrefetchItems { break }
            guard let url = resolveEffectiveUrl(rawUrl) else { continue }
            let key = url.absoluteString
            if seen.contains(key) || shared.image(forKey: key) != nil || shared.isFailed(url: key) {
                continue
            }
            seen.insert(key)
            resolvedUrls.append(url)
        }

        guard !resolvedUrls.isEmpty else { return nil }

        return Task.detached(priority: .utility) {
            await withTaskGroup(of: Void.self) { group in
                for url in resolvedUrls {
                    guard !Task.isCancelled else { break }
                    group.addTask(priority: .utility) {
                        guard !Task.isCancelled else { return }
                        await ImagePrefetchCoordinator.shared.withPermit {
                            guard !Task.isCancelled else { return }
                            _ = await ImageCache.shared.loadImage(
                                url: url,
                                resolveEffective: false,
                                cachePolicy: .returnCacheDataElseLoad,
                                maxPixelSize: maxPixelSize,
                                allowRetry: false
                            )
                        }
                    }
                }
            }
        }
    }
}

@MainActor
private final class PosterRevealPacer {
    static let shared = PosterRevealPacer()
    private var policy = PosterRevealPacerPolicy()

    func paceReveal() async {
        let delay = policy.reserveRevealDelay(now: Date())
        guard delay > 0.001 else { return }
        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
    }
}

private enum ImageReloadSignal: Sendable {
    case configOnly
    case configAndRetry(skipFailed: Bool)
    case retry(skipFailed: Bool)
}

/// Consolidates all 6 image-reload notifications into a single Combine publisher so every
/// poster cell in a scrolling grid attaches 1 subscription instead of 6.
@MainActor
private final class ImageReloadSignalCenter {
    static let shared = ImageReloadSignalCenter()
    let publisher = PassthroughSubject<ImageReloadSignal, Never>()
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        let nc = NotificationCenter.default

        nc.publisher(for: .posterQualityDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                ImageCache.clearResolvedUrlMemo()
                self?.publisher.send(.configOnly)
            }
            .store(in: &cancellables)

        nc.publisher(for: .mediaArtworkOverridesDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.publisher.send(.configOnly)
            }
            .store(in: &cancellables)

        nc.publisher(for: .imagesBaseURLDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                ImageCache.clearResolvedUrlMemo()
                self?.publisher.send(.configAndRetry(skipFailed: true))
            }
            .store(in: &cancellables)

        nc.publisher(for: .networkGatewayDidRecover)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.publisher.send(.retry(skipFailed: true))
            }
            .store(in: &cancellables)

        NetworkMonitor.shared.$reconnectGeneration
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.publisher.send(.retry(skipFailed: false))
            }
            .store(in: &cancellables)

        nc.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.publisher.send(.retry(skipFailed: true))
            }
            .store(in: &cancellables)
    }
}

public struct AsyncCachedImage<Placeholder: View, Content: View, Fallback: View>: View {
    public let url: URL?
    public let fallbackUrl: URL?
    public let cachePolicy: URLRequest.CachePolicy
    public let maxPixelSize: CGFloat
    private let isCatalogPoster: Bool
    public let revealsSmoothly: Bool
    public let revealStyle: ImageRevealStyle
    @ViewBuilder public let placeholder: () -> Placeholder
    @ViewBuilder public let content: (UIImage) -> Content
    @ViewBuilder public let fallback: () -> Fallback
    public var isExternalLoading: Binding<Bool>? = nil

    @State private var revision = 0
    @State private var configRefreshTick = 0

    public init(
        url: URL?,
        fallbackUrl: URL? = nil,
        cachePolicy: URLRequest.CachePolicy = .returnCacheDataElseLoad,
        maxPixelSize: CGFloat = 1440,
        isCatalogPoster: Bool = false,
        revealsSmoothly: Bool = true,
        revealStyle: ImageRevealStyle = .fade,
        isExternalLoading: Binding<Bool>? = nil,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder content: @escaping (UIImage) -> Content,
        @ViewBuilder fallback: @escaping () -> Fallback
    ) {
        self.url = url
        self.fallbackUrl = fallbackUrl
        self.cachePolicy = cachePolicy
        self.maxPixelSize = maxPixelSize
        self.isCatalogPoster = isCatalogPoster
        self.revealsSmoothly = revealsSmoothly
        self.revealStyle = revealStyle
        self.isExternalLoading = isExternalLoading
        self.placeholder = placeholder
        self.content = content
        self.fallback = fallback
    }

    public var body: some View {
        let _ = configRefreshTick
        let resolvedPrimary = ImageCache.resolveEffectiveUrl(url)
        let resolvedFallback = ImageCache.resolveEffectiveUrl(fallbackUrl)
        let identity = ImageRequestIdentity(
            primary: resolvedPrimary,
            fallback: resolvedFallback,
            policy: cachePolicy.rawValue,
            revision: revision,
            isCatalogPoster: isCatalogPoster
        )
        CachedImageRequestView(
            identity: identity,
            cachePolicy: cachePolicy,
            maxPixelSize: maxPixelSize,
            revealsSmoothly: revealsSmoothly,
            revealStyle: revealStyle,
            isExternalLoading: isExternalLoading,
            placeholder: placeholder,
            content: content,
            fallback: fallback
        )
        .id(identity)
        .onReceive(ImageReloadSignalCenter.shared.publisher) { signal in
            switch signal {
            case .configOnly:
                configRefreshTick += 1
            case .configAndRetry(let skipFailed):
                configRefreshTick += 1
                let nextPrimary = ImageCache.resolveEffectiveUrl(url)
                let nextFallback = ImageCache.resolveEffectiveUrl(fallbackUrl)
                retryImageIfNeeded(primary: nextPrimary, fallback: nextFallback, skipFailed: skipFailed)
            case .retry(let skipFailed):
                retryImageIfNeeded(primary: resolvedPrimary, fallback: resolvedFallback, skipFailed: skipFailed)
            }
        }
    }

    private func retryImageIfNeeded(primary: URL?, fallback: URL?, skipFailed: Bool) {
        let candidates = [primary, fallback].compactMap { $0 }
        guard !candidates.isEmpty else { return }
        if candidates.contains(where: { ImageCache.shared.image(forKey: $0.absoluteString) != nil }) {
            return
        }
        if skipFailed && candidates.allSatisfy({ ImageCache.shared.isFailed(url: $0.absoluteString) }) {
            return
        }
        revision += 1
    }
}

/// Immutable request inputs + SwiftUI identity isolate each load. No detached
/// notification tasks can race a new cell/URL, and cancellation is checked after
/// every suspension before any image is cached or published.
private struct CachedImageRequestView<Placeholder: View, Content: View, Fallback: View>: View {
    let identity: ImageRequestIdentity
    let cachePolicy: URLRequest.CachePolicy
    let maxPixelSize: CGFloat
    let revealsSmoothly: Bool
    let revealStyle: ImageRevealStyle
    let isExternalLoading: Binding<Bool>?
    let placeholder: () -> Placeholder
    let content: (UIImage) -> Content
    let fallback: () -> Fallback

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: UIImage?
    @State private var isLoading: Bool
    @State private var revealProgress: Double
    @State private var isRevealEffectActive: Bool
    @State private var keepPlaceholderMounted: Bool

    init(
        identity: ImageRequestIdentity,
        cachePolicy: URLRequest.CachePolicy,
        maxPixelSize: CGFloat,
        revealsSmoothly: Bool,
        revealStyle: ImageRevealStyle,
        isExternalLoading: Binding<Bool>?,
        placeholder: @escaping () -> Placeholder,
        content: @escaping (UIImage) -> Content,
        fallback: @escaping () -> Fallback
    ) {
        self.identity = identity
        self.cachePolicy = cachePolicy
        self.maxPixelSize = maxPixelSize
        self.revealsSmoothly = revealsSmoothly
        self.revealStyle = revealStyle
        self.isExternalLoading = isExternalLoading
        self.placeholder = placeholder
        self.content = content
        self.fallback = fallback
        let permitsMemory = cachePolicy == .returnCacheDataElseLoad || cachePolicy == .returnCacheDataDontLoad || cachePolicy == .useProtocolCachePolicy
        let cached = permitsMemory ? identity.primary.flatMap { ImageCache.shared.image(forKey: $0.absoluteString) } : nil
        let hasRequest = identity.primary != nil || identity.fallback != nil
        let instant = cached != nil || !revealsSmoothly
        _image = State(initialValue: cached)
        _isLoading = State(initialValue: cached == nil && hasRequest)
        _revealProgress = State(initialValue: instant ? 1.0 : 0.0)
        _isRevealEffectActive = State(initialValue: !instant && hasRequest)
        _keepPlaceholderMounted = State(initialValue: cached == nil && hasRequest)
    }

    private var usesMemoryCache: Bool {
        cachePolicy == .returnCacheDataElseLoad || cachePolicy == .returnCacheDataDontLoad || cachePolicy == .useProtocolCachePolicy
    }

    private var synchronousCachedImage: UIImage? {
        guard image == nil, usesMemoryCache, let primary = identity.primary else { return nil }
        return ImageCache.shared.image(forKey: primary.absoluteString)
    }

    private var vignetteCornerRadius: CGFloat? {
        guard !reduceMotion, case .vignetteMaterialize(let radius) = revealStyle else {
            return nil
        }
        return radius
    }

    var body: some View {
        let syncHit = synchronousCachedImage
        let displayImage = image ?? syncHit
        let isInstantSyncHit = (image == nil && syncHit != nil)
        let effectiveProgress = isInstantSyncHit ? 1.0 : revealProgress
        let initialScale = PosterPlaceholderPolicy.initialRevealScale(
            wasCachedInMemory: !revealsSmoothly || isInstantSyncHit,
            reduceMotion: reduceMotion
        )
        let currentScale = CGFloat(1.0 + (initialScale - 1.0) * (1.0 - effectiveProgress))
        let activeVignetteRadius = (isRevealEffectActive && !isInstantSyncHit) ? vignetteCornerRadius : nil
        let usesVignetteShader = activeVignetteRadius != nil

        // IMPORTANT: Use a real persistent ZStack container (never transparent `Group`) so
        // `.task(id: identity)` is NOT cancelled when `image` switches from nil to loaded.
        ZStack {
            if let displayImage {
                content(displayImage)
                    .modifier(
                        PosterVignetteRevealModifier(
                            progress: effectiveProgress,
                            cornerRadius: activeVignetteRadius ?? 12,
                            isActive: usesVignetteShader
                        )
                    )
                    .opacity(usesVignetteShader ? 1.0 : effectiveProgress)
                    .scaleEffect(currentScale)
                    .background {
                        if keepPlaceholderMounted && !isInstantSyncHit {
                            placeholder()
                                .modifier(
                                    PosterPlaceholderExitModifier(
                                        revealProgress: effectiveProgress,
                                        isVignetteMode: vignetteCornerRadius != nil
                                    )
                                )
                        }
                    }
            } else if isLoading {
                placeholder()
            } else {
                fallback()
            }
        }
        .task(id: identity) { await load() }
        .onAppear {
            if image != nil && revealProgress < 0.999 {
                revealProgress = 1.0
                isRevealEffectActive = false
                keepPlaceholderMounted = false
            }
        }
        .onChange(of: isLoading, initial: true) { _, value in
            isExternalLoading?.wrappedValue = value
        }
    }

    private func load() async {
        if image != nil {
            isLoading = false
            revealProgress = 1.0
            isRevealEffectActive = false
            keepPlaceholderMounted = false
            return
        }

        let candidates = [identity.primary, identity.fallback].compactMap { $0 }
        guard !candidates.isEmpty else {
            isLoading = false
            isRevealEffectActive = false
            keepPlaceholderMounted = false
            return
        }

        if usesMemoryCache {
            for candidate in candidates {
                if let cached = ImageCache.shared.image(forKey: candidate.absoluteString) {
                    guard !Task.isCancelled else { return }
                    image = cached
                    isLoading = false
                    revealProgress = 1.0
                    isRevealEffectActive = false
                    keepPlaceholderMounted = false
                    return
                }
            }
        }

        for candidate in candidates {
            guard !Task.isCancelled else { return }
            if let loaded = await ImageCache.shared.loadImage(
                url: candidate,
                resolveEffective: false,
                cachePolicy: cachePolicy,
                maxPixelSize: maxPixelSize,
                allowRetry: true,
                isCatalogPoster: identity.isCatalogPoster
            ) {
                guard !Task.isCancelled else { return }
                let isVignette = vignetteCornerRadius != nil
                let duration: TimeInterval
                if !revealsSmoothly {
                    duration = 0.0
                } else if isVignette {
                    duration = PosterPlaceholderPolicy.materializeDuration(wasCachedInMemory: false, reduceMotion: reduceMotion)
                } else {
                    duration = PosterPlaceholderPolicy.revealDuration(wasCachedInMemory: false, reduceMotion: reduceMotion)
                }

                if duration > 0 {
                    await PosterRevealPacer.shared.paceReveal()
                    guard !Task.isCancelled else { return }

                    // Mount decoded bitmap at progress 0 while placeholder stays alive so
                    // Core Animation binds the texture before the vignette reveal starts.
                    isRevealEffectActive = true
                    revealProgress = 0.0
                    image = loaded
                    isLoading = false

                    do {
                        try await Task.sleep(nanoseconds: 16_000_000)
                    } catch {
                        // Never strand a loaded image invisible if cancelled during frame yield.
                        revealProgress = 1.0
                        isRevealEffectActive = false
                        keepPlaceholderMounted = false
                        return
                    }
                    guard !Task.isCancelled else {
                        revealProgress = 1.0
                        isRevealEffectActive = false
                        keepPlaceholderMounted = false
                        return
                    }

                    let curve: Animation = isVignette
                        ? .timingCurve(0.16, 1.0, 0.30, 1.0, duration: duration)
                        : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: duration)
                    withAnimation(curve) {
                        revealProgress = 1.0
                    }

                    try? await Task.sleep(nanoseconds: UInt64((duration + 0.06) * 1_000_000_000))
                    // Detach both Metal reveal shader and placeholder TimelineView for 0% steady-state cost.
                    isRevealEffectActive = false
                    keepPlaceholderMounted = false
                } else {
                    image = loaded
                    isLoading = false
                    revealProgress = 1.0
                    isRevealEffectActive = false
                    keepPlaceholderMounted = false
                }
                return
            }
        }

        guard !Task.isCancelled else { return }
        image = nil
        isLoading = false
        isRevealEffectActive = false
        keepPlaceholderMounted = false
    }
}

extension AsyncCachedImage where Fallback == Placeholder {
    public init(
        url: URL?,
        fallbackUrl: URL? = nil,
        cachePolicy: URLRequest.CachePolicy = .returnCacheDataElseLoad,
        maxPixelSize: CGFloat = 1440,
        revealsSmoothly: Bool = true,
        revealStyle: ImageRevealStyle = .fade,
        isExternalLoading: Binding<Bool>? = nil,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder content: @escaping (UIImage) -> Content
    ) {
        self.init(
            url: url,
            fallbackUrl: fallbackUrl,
            cachePolicy: cachePolicy,
            maxPixelSize: maxPixelSize,
            revealsSmoothly: revealsSmoothly,
            revealStyle: revealStyle,
            isExternalLoading: isExternalLoading,
            placeholder: placeholder,
            content: content,
            fallback: placeholder
        )
    }

    public init(
        urlString: String?,
        fallbackUrlString: String? = nil,
        cachePolicy: URLRequest.CachePolicy = .returnCacheDataElseLoad,
        maxPixelSize: CGFloat = 1440,
        revealsSmoothly: Bool = true,
        revealStyle: ImageRevealStyle = .fade,
        isExternalLoading: Binding<Bool>? = nil,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder content: @escaping (UIImage) -> Content
    ) {
        let u = urlString.flatMap { URL(string: $0) }
        let f = fallbackUrlString.flatMap { URL(string: $0) }
        self.init(
            url: u,
            fallbackUrl: f,
            cachePolicy: cachePolicy,
            maxPixelSize: maxPixelSize,
            revealsSmoothly: revealsSmoothly,
            revealStyle: revealStyle,
            isExternalLoading: isExternalLoading,
            placeholder: placeholder,
            content: content,
            fallback: placeholder
        )
    }
}
