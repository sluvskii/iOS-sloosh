import SwiftUI
import UIKit
import ImageIO
import Combine

public final class ImageCache {
    public static let shared = ImageCache()
    private let cache = NSCache<NSString, UIImage>()

    /// Сеть для картинок: короткий таймаут ожидания ответа, чтобы при блокировке
    /// хостинга постеры не «висели» по минуте (системный таймаут по умолчанию — 60 с).
    /// timeoutIntervalForRequest — это простой между пакетами, поэтому медленная,
    /// но живая загрузка больших кадров не обрывается.
    public static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 35
        config.requestCachePolicy = .useProtocolCachePolicy
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config)
    }()
    
    private init() {
        // 120 MB in memory (40 MB in Low Power) prevents large backdrops from evicting visible cards during swipes
        let limit = ProcessInfo.processInfo.isLowPowerModeEnabled ? 40 * 1024 * 1024 : 120 * 1024 * 1024
        cache.totalCostLimit = limit
        
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.clear()
        }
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
                    return UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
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
        failedLock.lock()
        failures.clear()
        failedLock.unlock()
    }

    public static func resolveEffectiveUrl(_ targetUrl: URL?) -> URL? {
        ImageProxyURLRewriter.rewrite(
            url: targetUrl,
            activeImagesBaseURL: MoviesApi.activeImagesBaseURL,
            isLowQuality: NetworkMonitor.currentAdaptivePolicySnapshot.effectiveLowQualityPosters
        )
    }

    public static func prefetch(urls: [URL]) {
        let policy = NetworkMonitor.currentAdaptivePolicySnapshot
        guard policy.allowsBackgroundPrefetch, policy.maxPrefetchItems > 0 else { return }
        for rawUrl in urls.prefix(policy.maxPrefetchItems) {
            guard let url = resolveEffectiveUrl(rawUrl) else { continue }
            if shared.image(forKey: url.absoluteString) != nil {
                continue
            }
            
            Task.detached(priority: .userInitiated) {
                var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
                request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                
                if let cached = URLCache.shared.cachedResponse(for: request),
                   let decoded = await ImageCache.decodeImage(from: cached.data) {
                    shared.insertImage(decoded, forKey: url.absoluteString)
                    return
                }
                
                if let (data, resp) = try? await ImageCache.session.data(for: request),
                   let http = resp as? HTTPURLResponse, http.statusCode == 200,
                   let decoded = await ImageCache.decodeImage(from: data) {
                    let cachedResponse = CachedURLResponse(response: http, data: data)
                    URLCache.shared.storeCachedResponse(cachedResponse, for: request)
                    shared.insertImage(decoded, forKey: url.absoluteString)
                }
            }
        }
    }
}

public struct AsyncCachedImage<Placeholder: View, Content: View, Fallback: View>: View {
    public let url: URL?
    public let fallbackUrl: URL?
    public let cachePolicy: URLRequest.CachePolicy
    @ViewBuilder public let placeholder: () -> Placeholder
    @ViewBuilder public let content: (UIImage) -> Content
    @ViewBuilder public let fallback: () -> Fallback
    public var isExternalLoading: Binding<Bool>? = nil
    
    @State private var revision = 0

    public init(
        url: URL?,
        fallbackUrl: URL? = nil,
        cachePolicy: URLRequest.CachePolicy = .returnCacheDataElseLoad,
        isExternalLoading: Binding<Bool>? = nil,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder content: @escaping (UIImage) -> Content,
        @ViewBuilder fallback: @escaping () -> Fallback
    ) {
        self.url = url
        self.fallbackUrl = fallbackUrl
        self.cachePolicy = cachePolicy
        self.isExternalLoading = isExternalLoading
        self.placeholder = placeholder
        self.content = content
        self.fallback = fallback
        
    }

    public var body: some View {
        let identity = ImageRequestIdentity(primary: ImageCache.resolveEffectiveUrl(url),
                                            fallback: ImageCache.resolveEffectiveUrl(fallbackUrl),
                                            policy: cachePolicy.rawValue, revision: revision)
        CachedImageRequestView(identity: identity, cachePolicy: cachePolicy,
                               isExternalLoading: isExternalLoading,
                               placeholder: placeholder, content: content, fallback: fallback)
            .id(identity)
            .onReceive(NotificationCenter.default.publisher(for: .posterQualityDidChange)) { _ in revision += 1 }
            .onReceive(NotificationCenter.default.publisher(for: .useLogosInCatalogDidChange)) { _ in revision += 1 }
            .onReceive(NotificationCenter.default.publisher(for: .mediaArtworkOverridesDidChange)) { _ in revision += 1 }
            .onReceive(NotificationCenter.default.publisher(for: .imagesBaseURLDidChange)) { _ in revision += 1 }
            .onReceive(NetworkMonitor.shared.$reconnectGeneration.dropFirst()) { _ in
                if let key = ImageCache.resolveEffectiveUrl(url)?.absoluteString,
                   ImageCache.shared.image(forKey: key) != nil {
                    return
                }
                revision += 1
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                if let key = ImageCache.resolveEffectiveUrl(url)?.absoluteString,
                   ImageCache.shared.image(forKey: key) != nil {
                    return
                }
                revision += 1
            }
    }
}

/// Immutable request inputs + SwiftUI identity isolate each load. No detached
/// notification tasks can race a new cell/URL, and cancellation is checked after
/// every suspension before any image is cached or published.
private struct CachedImageRequestView<Placeholder: View, Content: View, Fallback: View>: View {
    let identity: ImageRequestIdentity
    let cachePolicy: URLRequest.CachePolicy
    let isExternalLoading: Binding<Bool>?
    let placeholder: () -> Placeholder
    let content: (UIImage) -> Content
    let fallback: () -> Fallback
    @State private var image: UIImage?
    @State private var isLoading = true

    init(identity: ImageRequestIdentity, cachePolicy: URLRequest.CachePolicy, isExternalLoading: Binding<Bool>?,
         placeholder: @escaping () -> Placeholder, content: @escaping (UIImage) -> Content, fallback: @escaping () -> Fallback) {
        self.identity = identity
        self.cachePolicy = cachePolicy
        self.isExternalLoading = isExternalLoading
        self.placeholder = placeholder
        self.content = content
        self.fallback = fallback
        let permitsMemory = cachePolicy == .returnCacheDataElseLoad || cachePolicy == .returnCacheDataDontLoad || cachePolicy == .useProtocolCachePolicy
        let cached = permitsMemory ? identity.primary.flatMap { ImageCache.shared.image(forKey: $0.absoluteString) } : nil
        _image = State(initialValue: cached)
        _isLoading = State(initialValue: cached == nil && (identity.primary != nil || identity.fallback != nil))
    }

    private var usesMemoryCache: Bool {
        cachePolicy == .returnCacheDataElseLoad || cachePolicy == .returnCacheDataDontLoad || cachePolicy == .useProtocolCachePolicy
    }
    private var current: UIImage? {
        if let image { return image }
        guard usesMemoryCache, let primary = identity.primary else { return nil }
        return ImageCache.shared.image(forKey: primary.absoluteString)
    }
    var body: some View {
        Group {
            if let image = current { content(image) }
            else if isLoading { placeholder() }
            else { fallback() }
        }
        .task(id: identity) { await load() }
        .onChange(of: isLoading, initial: true) { _, value in isExternalLoading?.wrappedValue = value }
    }

    private func decoded(_ data: Data) async -> UIImage? {
        await ImageCache.decodeImage(from: data)
    }

    private func load() async {
        for candidate in [identity.primary, identity.fallback].compactMap({ $0 }) {
            guard !Task.isCancelled else { return }
            let key = candidate.absoluteString
            if usesMemoryCache, let cached = ImageCache.shared.image(forKey: key) {
                image = cached; isLoading = false
                return
            }
            if ImageCache.shared.isFailed(url: key) { continue }
            var request = URLRequest(url: candidate, cachePolicy: cachePolicy)
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            if cachePolicy == .returnCacheDataElseLoad || cachePolicy == .returnCacheDataDontLoad,
               let cached = URLCache.shared.cachedResponse(for: request), let prepared = await decoded(cached.data) {
                guard !Task.isCancelled else { return }
                ImageCache.shared.insertImage(prepared, forKey: key)
                image = prepared; isLoading = false
                return
            }
            for attempt in 0..<2 {
                guard !Task.isCancelled else { return }
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard !Task.isCancelled else { return }
                }
                do {
                    let (data, response) = try await ImageCache.session.data(for: request)
                    guard !Task.isCancelled else { return }
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        if http.statusCode == 404 {
                            URLCache.shared.removeCachedResponse(for: request)
                            ImageCache.shared.markFailed(url: key)
                            break
                        }
                        if (500...599).contains(http.statusCode), attempt == 0 {
                            continue
                        }
                        ImageCache.shared.logNetworkFailure(
                            host: candidate.host ?? "unknown",
                            detail: "http_\(http.statusCode)"
                        )
                        break
                    }
                    guard let prepared = await decoded(data), !Task.isCancelled else {
                        if attempt == 0 { continue }
                        break
                    }
                    ImageCache.shared.insertImage(prepared, forKey: key)
                    image = prepared; isLoading = false
                    return
                } catch let urlError as URLError {
                    if urlError.code == .cancelled { return }
                    guard !Task.isCancelled else { return }
                    if attempt == 0 {
                        continue
                    }
                    ImageCache.shared.logNetworkFailure(
                        host: candidate.host ?? "unknown",
                        detail: "url_err=\(urlError.code.rawValue)"
                    )
                } catch {
                    guard !Task.isCancelled else { return }
                    break
                }
            }
        }
        guard !Task.isCancelled else { return }
        image = nil; isLoading = false
    }
}

extension AsyncCachedImage where Fallback == Placeholder {
    public init(
        url: URL?,
        fallbackUrl: URL? = nil,
        cachePolicy: URLRequest.CachePolicy = .returnCacheDataElseLoad,
        isExternalLoading: Binding<Bool>? = nil,
        @ViewBuilder placeholder: @escaping () -> Placeholder,
        @ViewBuilder content: @escaping (UIImage) -> Content
    ) {
        self.init(
            url: url,
            fallbackUrl: fallbackUrl,
            cachePolicy: cachePolicy,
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
            isExternalLoading: isExternalLoading,
            placeholder: placeholder,
            content: content,
            fallback: placeholder
        )
    }
}
