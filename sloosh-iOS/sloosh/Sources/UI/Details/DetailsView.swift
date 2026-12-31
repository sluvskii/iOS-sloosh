import SwiftUI
import Combine
import Photos
import ImageIO

// The pager, single-image fallback and loading state share one edge treatment.
// Keep the blur outside the slides so it stays still during horizontal paging.
struct BackdropFade: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let fade = LinearGradient(stops: [
        .init(color: .clear, location: 0),
        .init(color: .black.opacity(0.40), location: 0.06),
        .init(color: .black.opacity(0.85), location: 0.12),
        .init(color: .black, location: 0.18),
        .init(color: .black, location: 0.32),
        .init(color: .black.opacity(0.96), location: 0.41),
        .init(color: .black.opacity(0.84), location: 0.50),
        .init(color: .black.opacity(0.64), location: 0.59),
        .init(color: .black.opacity(0.40), location: 0.68),
        .init(color: .black.opacity(0.18), location: 0.77),
        .init(color: .black.opacity(0.05), location: 0.86),
        .init(color: .black.opacity(0.008), location: 0.93),
        .init(color: .clear, location: 0.98)
    ], startPoint: .top, endPoint: .bottom)

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if !reduceTransparency {
                    GeometryReader { proxy in
                        Rectangle()
                            .fill(.thinMaterial)
                            .mask(LinearGradient(stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black.opacity(0.08), location: 0.20),
                                .init(color: .black.opacity(0.48), location: 0.46),
                                .init(color: .black.opacity(0.92), location: 0.70),
                                .init(color: .black, location: 1)
                            ], startPoint: .top, endPoint: .bottom))
                            .frame(height: proxy.size.height * 0.52)
                            .frame(maxHeight: .infinity, alignment: .bottom)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .mask(Self.fade)
    }
}

struct RemoteBackdropView: View {
    let url: URL?
    let fallbackUrl: URL?
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        AsyncCachedImage(url: url, fallbackUrl: fallbackUrl) {
            Color.black.opacity(0.3)
                .frame(width: width, height: height)
        } content: { image in
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: width, height: height)
                .clipped()
        } fallback: {
            Color.black.opacity(0.3)
                .frame(width: width, height: height)
        }
        .frame(width: width, height: height)
    }
}

struct BackdropCarouselView: View {
    @AppStorage("posterQuality") private var posterQuality = "high"
    let urls: [String]
    let fallbackUrl: URL?
    let width: CGFloat
    let height: CGFloat
    @Binding var selectedIndex: Int
    @Binding var timerProgress: CGFloat
    var isHeaderVisible: Bool = true
    var isPaused: Bool = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if urls.count <= 1 {
                let firstUrl = urls.first.flatMap { URL(string: $0) }
                RemoteBackdropView(
                    url: firstUrl,
                    fallbackUrl: fallbackUrl,
                    width: width,
                    height: height
                )
            } else {
                BackdropPagingRepresentable(
                    urls: urls,
                    fallbackUrl: fallbackUrl,
                    selectedIndex: $selectedIndex,
                    timerProgress: $timerProgress,
                    isHeaderVisible: isHeaderVisible,
                    isPaused: isPaused,
                    scenePhase: scenePhase
                )
            }
        }
        .id("\(posterQuality)|\(urls.joined(separator: "|"))|\(fallbackUrl?.absoluteString ?? "")")
        .frame(width: width, height: height)
        .modifier(BackdropFade())
    }
}

private struct BackdropPagingRepresentable: UIViewControllerRepresentable {
    let urls: [String]
    let fallbackUrl: URL?
    @Binding var selectedIndex: Int
    @Binding var timerProgress: CGFloat
    var isHeaderVisible: Bool
    var isPaused: Bool = false
    var scenePhase: ScenePhase

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pageVC = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [UIPageViewController.OptionsKey.interPageSpacing: 0]
        )
        pageVC.view.backgroundColor = .clear
        pageVC.dataSource = context.coordinator
        pageVC.delegate = context.coordinator

        if let scrollView = pageVC.view.subviews.first(where: { $0 is UIScrollView }) as? UIScrollView {
            scrollView.delegate = context.coordinator
        }

        context.coordinator.pageViewController = pageVC
        let initialIndex = (selectedIndex >= 0 && selectedIndex < urls.count) ? selectedIndex : 0
        context.coordinator.currentIndex = initialIndex
        context.coordinator.currentUrls = urls
        let initialVC = context.coordinator.makeSlideVC(index: initialIndex)
        pageVC.setViewControllers([initialVC], direction: .forward, animated: false)

        // Запускаем таймер на следующем тике runloop, когда вью уже смонтирована в окно
        if !isPaused {
            DispatchQueue.main.async { [weak coordinator = context.coordinator] in
                coordinator?.startTimer()
            }
        }
        return pageVC
    }

    func updateUIViewController(_ pageVC: UIPageViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self

        let count = urls.count
        guard count > 1 else { return }

        // Если список URL изменился (динамический оверрайд из сети или сохраненный пресет)
        if coordinator.currentUrls != urls {
            coordinator.currentUrls = urls
            let targetIndex = (selectedIndex >= 0 && selectedIndex < count) ? selectedIndex : 0
            coordinator.currentIndex = targetIndex
            let targetVC = coordinator.makeSlideVC(index: targetIndex)
            pageVC.setViewControllers([targetVC], direction: .forward, animated: false)
            if !isPaused {
                coordinator.startTimer()
            }
            return
        }

        // Если selectedIndex изменился извне (например, по тапу на полоску индикатора)
        if !coordinator.isUserDragging && !coordinator.isTransitioning {
            let targetIndex = selectedIndex % count
            if targetIndex != coordinator.currentIndex {
                let direction: UIPageViewController.NavigationDirection = targetIndex >= coordinator.currentIndex ? .forward : .reverse
                coordinator.currentIndex = targetIndex
                let targetVC = coordinator.makeSlideVC(index: targetIndex)
                coordinator.isTransitioning = true
                pageVC.setViewControllers([targetVC], direction: direction, animated: true) { [weak coordinator] _ in
                    coordinator?.isTransitioning = false
                }
                if !isPaused {
                    coordinator.startTimer()
                }
            }
        }

        let isAppActive = scenePhase == .active
        let canAutoScroll = isHeaderVisible && isAppActive && !isPaused
        if !canAutoScroll {
            coordinator.stopTimer(deferBindingUpdate: true)
        } else if coordinator.timerTask == nil && !coordinator.isUserDragging && !coordinator.isTransitioning {
            DispatchQueue.main.async { [weak coordinator] in
                coordinator?.startTimer()
            }
        }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIScrollViewDelegate {
        var parent: BackdropPagingRepresentable
        weak var pageViewController: UIPageViewController?
        var currentIndex: Int = 0
        var currentUrls: [String] = []
        var isUserDragging: Bool = false
        var isTransitioning: Bool = false
        var timerTask: Task<Void, Never>?

        init(_ parent: BackdropPagingRepresentable) {
            self.parent = parent
            self.currentIndex = (parent.selectedIndex >= 0 && parent.selectedIndex < parent.urls.count) ? parent.selectedIndex : 0
            self.currentUrls = parent.urls
        }

        func makeSlideVC(index: Int) -> BackdropSlideViewController {
            let safeIndex = ((index % parent.urls.count) + parent.urls.count) % parent.urls.count
            return BackdropSlideViewController(
                index: safeIndex,
                urlString: parent.urls[safeIndex],
                fallbackUrl: parent.fallbackUrl
            )
        }

        // MARK: - UIPageViewControllerDataSource (Infinite Looping)
        func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard let slideVC = viewController as? BackdropSlideViewController, parent.urls.count > 1 else { return nil }
            let prevIndex = (slideVC.index - 1 + parent.urls.count) % parent.urls.count
            return makeSlideVC(index: prevIndex)
        }

        func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard let slideVC = viewController as? BackdropSlideViewController, parent.urls.count > 1 else { return nil }
            let nextIndex = (slideVC.index + 1) % parent.urls.count
            return makeSlideVC(index: nextIndex)
        }

        // MARK: - UIPageViewControllerDelegate
        func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            isTransitioning = false
            if let currentVC = pageViewController.viewControllers?.first as? BackdropSlideViewController {
                let actualIndex = currentVC.index
                currentIndex = actualIndex
                if parent.selectedIndex != actualIndex {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        parent.selectedIndex = actualIndex
                    }
                }
            }
            if !parent.isPaused {
                startTimer()
            }
        }

        // MARK: - UIScrollViewDelegate (Real-time gesture & drag tracking)
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            isUserDragging = true
            stopTimer()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard isUserDragging, !isTransitioning else { return }
            let width = scrollView.bounds.width
            guard width > 0, parent.urls.count > 1 else { return }
            let count = parent.urls.count
            let offset = scrollView.contentOffset.x
            let delta = offset - width

            // Как только пользователь перетянул задник более чем на 45% ширины экрана,
            // капсула мгновенно переключается на новый задник прямо под пальцем
            if delta > width * 0.45 {
                let nextIndex = (currentIndex + 1) % count
                if parent.selectedIndex != nextIndex {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        parent.selectedIndex = nextIndex
                    }
                }
            } else if delta < -width * 0.45 {
                let prevIndex = (currentIndex - 1 + count) % count
                if parent.selectedIndex != prevIndex {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        parent.selectedIndex = prevIndex
                    }
                }
            } else if abs(delta) < width * 0.35 {
                // Если пользователь вернул палец обратно к центру
                if parent.selectedIndex != currentIndex {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        parent.selectedIndex = currentIndex
                    }
                }
            }
        }

        func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
            let width = scrollView.bounds.width
            guard width > 0, parent.urls.count > 1 else { return }
            let count = parent.urls.count
            let targetX = targetContentOffset.pointee.x

            // В момент отрыва пальца UIKit уже точно знает целевую страницу:
            // мгновенно переключаем капсулу, не дожидаясь окончания замедления
            let targetIndex: Int
            if targetX > width * 1.4 {
                targetIndex = (currentIndex + 1) % count
            } else if targetX < width * 0.6 {
                targetIndex = (currentIndex - 1 + count) % count
            } else {
                targetIndex = currentIndex
            }

            if parent.selectedIndex != targetIndex {
                withAnimation(.easeInOut(duration: 0.2)) {
                    parent.selectedIndex = targetIndex
                }
            }
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                isUserDragging = false
                startTimer()
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            isUserDragging = false
            startTimer()
        }

        // MARK: - Timer & Progress
        func stopTimer(deferBindingUpdate: Bool = false) {
            timerTask?.cancel()
            timerTask = nil
            guard parent.timerProgress != 0 else { return }
            if deferBindingUpdate {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.parent.timerProgress != 0 else { return }
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        self.parent.timerProgress = 0.0
                    }
                }
            } else {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    parent.timerProgress = 0.0
                }
            }
        }

        func startTimer() {
            stopTimer()
            guard parent.urls.count > 1, parent.isHeaderVisible, parent.scenePhase == .active, !parent.isPaused, !isUserDragging else { return }

            // Prefetch adjacent backdrops
            let count = parent.urls.count
            let nextIdx = (currentIndex + 1) % count
            let prevIdx = (currentIndex - 1 + count) % count
            let prefetchUrls = [parent.urls[nextIdx], parent.urls[prevIdx]].compactMap { URL(string: $0) }
            ImageCache.prefetch(urls: prefetchUrls)

            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                parent.timerProgress = 0.0
            }

            withAnimation(.linear(duration: 5.0)) {
                parent.timerProgress = 1.0
            }

            timerTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self = self, !Task.isCancelled else { return }
                guard self.parent.isHeaderVisible, self.parent.scenePhase == .active, !self.parent.isPaused, !self.isUserDragging, !self.isTransitioning else { return }
                guard let pageVC = self.pageViewController, self.parent.urls.count > 1 else { return }

                let count = self.parent.urls.count
                let nextIndex = (self.currentIndex + 1) % count
                let nextVC = self.makeSlideVC(index: nextIndex)

                // 1. Сразу обновляем индекс, чтобы капсула начала сужаться в точку синхронно со стартом перелистывания
                self.currentIndex = nextIndex
                withAnimation(.easeInOut(duration: 0.35)) {
                    if self.parent.selectedIndex != nextIndex {
                        self.parent.selectedIndex = nextIndex
                    }
                }

                // 2. Запускаем анимацию перелистывания в UIPageViewController
                self.isTransitioning = true
                pageVC.setViewControllers([nextVC], direction: .forward, animated: true) { [weak self] completed in
                    guard let self = self else { return }
                    self.isTransitioning = false
                    if !completed {
                        if let currentVC = self.pageViewController?.viewControllers?.first as? BackdropSlideViewController {
                            self.currentIndex = currentVC.index
                            if self.parent.selectedIndex != currentVC.index {
                                self.parent.selectedIndex = currentVC.index
                            }
                        }
                    }
                }

                // 3. Сразу запускаем таймер прогресса для новой активной полоски
                if !self.parent.isPaused {
                    self.startTimer()
                }
            }
        }

        deinit {
            timerTask?.cancel()
        }
    }
}

private final class BackdropSlideViewController: UIViewController {
    let index: Int
    let urlString: String
    let fallbackUrl: URL?
    private let imageView = UIImageView()
    private var loadTask: Task<Void, Never>?

    init(index: Int, urlString: String, fallbackUrl: URL?) {
        self.index = index
        self.urlString = urlString
        self.fallbackUrl = fallbackUrl
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.3)
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(imageView)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: view.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        loadImage()
    }

    private func loadImage() {
        loadTask?.cancel()
        // Immutable slide inputs; primary and poster fallback both use the same
        // effective-key cache policy as catalog images (never raw URL aliases).
        let candidates = [URL(string: urlString), fallbackUrl].compactMap { ImageCache.resolveEffectiveUrl($0) }
        if let first = candidates.first, let cached = ImageCache.shared.image(forKey: first.absoluteString) {
            imageView.image = cached
            return
        }
        loadTask = Task { [weak self] in
            for url in candidates {
                guard !Task.isCancelled else { return }
                if let decoded = await ImageCache.shared.loadImage(
                    url: url,
                    resolveEffective: false,
                    cachePolicy: .returnCacheDataElseLoad,
                    maxPixelSize: 1440,
                    allowRetry: true
                ) {
                    guard !Task.isCancelled else { return }
                    self?.imageView.image = decoded
                    return
                }
            }
        }
    }

    deinit {
        loadTask?.cancel()
    }
}

struct BackdropPageIndicator: View {
    let count: Int
    @Binding var selectedIndex: Int
    let progress: CGFloat
    var isAutoAdvance: Bool = false
    
    private let activeWidth: CGFloat = 18
    private let inactiveWidth: CGFloat = 5
    private let pillHeight: CGFloat = 4.5
    
    var body: some View {
        if count > 1 {
            HStack(spacing: 5) {
                ForEach(0..<min(count, 8), id: \.self) { idx in
                    let isSelected = idx == selectedIndex
                    let currentWidth = isSelected ? activeWidth : inactiveWidth
                    
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.32))
                        
                        if isSelected {
                            if isAutoAdvance {
                                Rectangle()
                                    .fill(Color.white)
                                    .frame(width: activeWidth * max(0.0, min(1.0, progress)))
                            } else {
                                Capsule()
                                    .fill(Color.white)
                            }
                        }
                    }
                    .frame(width: currentWidth, height: pillHeight)
                    .clipShape(Capsule())
                    .animation(.easeInOut(duration: 0.25), value: isSelected)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.35)) {
                            selectedIndex = idx
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .glassEffect(in: Capsule())
            .padding(.bottom, 2)
        }
    }
}

struct RemoteLogoView: View {
    let url: URL?
    let fallbackTitle: String
    var alignment: Alignment = .center
    var isTopBar: Bool = false
    
    private func title(loading: Bool) -> some View {
        Text(CatalogFallbackTitleStyle.displayTitle(fallbackTitle))
            .font(.custom(CatalogFallbackTitleStyle.postScriptName, size: isTopBar ? 19 : 34,
                          relativeTo: isTopBar ? .headline : .largeTitle).leading(.tight))
            .tracking(isTopBar ? -0.2 : -0.45)
            .foregroundStyle(.white)
            .lineLimit(isTopBar ? 1 : 2)
            .minimumScaleFactor(0.7)
            .multilineTextAlignment(alignment == .leading ? .leading : .center)
            .detailLogoLoading(loading)
            .shadow(color: .black.opacity(0.55), radius: 5, y: 2)
            .padding(.horizontal, alignment == .center && !isTopBar ? 16 : 0)
            .frame(maxWidth: isTopBar ? nil : 300, maxHeight: isTopBar ? 32 : 110, alignment: alignment)
            .frame(maxWidth: .infinity, alignment: alignment)
            .accessibilityLabel(fallbackTitle)
    }

    var body: some View {
        AsyncCachedImage(url: url) {
            title(loading: true)
        } content: { image in
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: isTopBar ? nil : 300, maxHeight: isTopBar ? 32 : 110, alignment: alignment)
                .padding(.horizontal, alignment == .center ? (isTopBar ? 0 : 16) : 0)
                .shadow(color: .black.opacity(isTopBar ? 0.0 : 0.35), radius: 8, x: 0, y: 4)
                .frame(maxWidth: .infinity, alignment: alignment)
                .accessibilityLabel(fallbackTitle)
        } fallback: {
            title(loading: false)
        }
        .id(url?.absoluteString ?? fallbackTitle)
        .frame(maxWidth: .infinity, alignment: alignment)
    }
}

struct DetailsView: View {
    let movieId: String
    let mediaType: String?
    let navigationTransitionID: String?
    let navigationTransitionNamespace: Namespace.ID?
    let initialStudio: StudioBrand?
    @StateObject private var viewModel: DetailsViewModel
    
    init(
        movieId: String,
        mediaType: String? = nil,
        navigationTransitionID: String? = nil,
        navigationTransitionNamespace: Namespace.ID? = nil,
        initialStudio: StudioBrand? = nil
    ) {
        self.movieId = movieId
        self.mediaType = mediaType
        self.navigationTransitionID = navigationTransitionID
        self.navigationTransitionNamespace = navigationTransitionNamespace
        self.initialStudio = initialStudio
        let vm = DetailsViewModel(id: movieId, type: mediaType)
        _viewModel = StateObject(wrappedValue: vm)
    }

    init(
        movieId: String,
        navigationTransitionID: String? = nil,
        navigationTransitionNamespace: Namespace.ID? = nil,
        initialStudio: StudioBrand? = nil
    ) {
        self.init(
            movieId: movieId,
            mediaType: nil,
            navigationTransitionID: navigationTransitionID,
            navigationTransitionNamespace: navigationTransitionNamespace,
            initialStudio: initialStudio
        )
    }
    
    @State private var showPlayer = false
    @State private var pendingPlayerLaunch = false
    @State private var showSourceSheet = false
    @State private var selectedIframeUrl: String? = nil
    @State private var sourceSheetTitle = ""
    @State private var sourceSheetSeason: Int? = nil
    @State private var sourceSheetEpisode: Int? = nil
    @State private var sourceFetchTask: Task<Void, Never>?
    @State private var sourceSheetMode: SourceSelectionMode = .play
    @Namespace private var transition
    @State private var sourceSheetSourceID: String = "playBtn"
    
    @State private var playerKpId: Int?
    @State private var playerTmdbId: Int?
    @State private var playerMediaKey: String?
    @State private var playerSeason: Int?
    @State private var playerEpisode: Int?
    @State private var playerVoiceover: String?
    @State private var playerStreamUrl: String?
    @State private var playerVoices: [String] = []
    @State private var playerSubtitles: [PlaybackSubtitle] = []
    @State private var playerQuality: VideoQualityPreference? = nil
    @State private var playerSeriesResult: AllohaApiResult?
    @State private var playerCustomHeaders: [String: String]? = nil
    @State private var playerStreamSource: MediaStreamSource = .source1
    @State private var playerEpisodeSubtitles: [EpisodeKey: [PlaybackSubtitle]] = [:]
    @State private var playerBackupAllohaResult: AllohaApiResult? = nil
    @State private var playerBackupCollapsResult: CollapsParser.ParseResult? = nil
    @State private var movieToDelete: DownloadItem? = nil
    @State private var showDeleteMovieAlert = false
    @State private var showShareToFriendSheet = false
    @State private var directPlaybackMovie: MediaDto? = nil
    @State private var pendingDirectPlayerConfig: PlayerConfig? = nil
    @State private var directPlaybackTitle: String? = nil
    @State private var selectedTrailer: TrailerVideoDto? = nil
    @State private var showArtworkPickerSheet = false
    @ObservedObject private var mediaOverrides = MediaOverridesRepository.shared
    @AppStorage("autoAdvanceBackdrops") private var autoAdvanceBackdrops = false

    private enum DetailsOuterSheetDestination: Identifiable {
        case shareToFriend
        case artworkPicker
        case trailer(TrailerVideoDto)
        case directPlay(MediaDto)

        var id: String {
            switch self {
            case .shareToFriend: return "shareToFriend"
            case .artworkPicker: return "artworkPicker"
            case .trailer(let trailer): return "trailer_\(trailer.id)"
            case .directPlay(let movie): return "directPlay_\(movie.id)"
            }
        }
    }

    private var activeOuterSheet: Binding<DetailsOuterSheetDestination?> {
        Binding(
            get: {
                if let movie = directPlaybackMovie { return .directPlay(movie) }
                if let trailer = selectedTrailer { return .trailer(trailer) }
                if showArtworkPickerSheet { return .artworkPicker }
                if showShareToFriendSheet { return .shareToFriend }
                return nil
            },
            set: { newValue in
                switch newValue {
                case .shareToFriend:
                    showArtworkPickerSheet = false
                    selectedTrailer = nil
                    directPlaybackMovie = nil
                    showShareToFriendSheet = true
                case .artworkPicker:
                    showShareToFriendSheet = false
                    selectedTrailer = nil
                    directPlaybackMovie = nil
                    showArtworkPickerSheet = true
                case .trailer(let trailer):
                    showShareToFriendSheet = false
                    showArtworkPickerSheet = false
                    directPlaybackMovie = nil
                    selectedTrailer = trailer
                case .directPlay(let movie):
                    showShareToFriendSheet = false
                    showArtworkPickerSheet = false
                    selectedTrailer = nil
                    directPlaybackMovie = movie
                case .none:
                    showShareToFriendSheet = false
                    showArtworkPickerSheet = false
                    selectedTrailer = nil
                    directPlaybackMovie = nil
                }
            }
        )
    }

    private var isAnyModalPresented: Bool {
        showSourceSheet || showPlayer || showShareToFriendSheet || showArtworkPickerSheet || selectedTrailer != nil || directPlaybackMovie != nil
    }

    private var isBackdropPaused: Bool {
        isAnyModalPresented || !autoAdvanceBackdrops
    }

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dismiss) private var dismiss

    @State private var dominantBackdropColor: UIColor? = nil
    @State private var dominantPosterColor: UIColor? = nil
    @State private var selectedBackdropIndex: Int = 0
    @State private var backdropTimerProgress: CGFloat = 0.0

    private func currentBackdropUrl(for details: MediaDetailsDto) -> String? {
        let urls = details.displayBackdropUrls
        if !urls.isEmpty && selectedBackdropIndex >= 0 && selectedBackdropIndex < urls.count {
            return urls[selectedBackdropIndex]
        }
        return details.displayBackdropUrl
    }

    @ViewBuilder
    private func backdropContextMenu(for details: MediaDetailsDto) -> some View {
        let activeBackdrop = currentBackdropUrl(for: details)
        let allBackdrops = details.displayBackdropUrls
        let currentIndex = (selectedBackdropIndex >= 0 && selectedBackdropIndex < allBackdrops.count) ? selectedBackdropIndex : 0

        Button {
            Task { await saveImage(from: activeBackdrop, label: "обложка") }
        } label: {
            Label(
                allBackdrops.count > 1 ? "Сохранить текущую обложку (\(currentIndex + 1) из \(allBackdrops.count))" : "Сохранить обложку",
                systemImage: "photo.badge.arrow.down"
            )
        }

        if allBackdrops.count > 1 {
            Menu {
                Button {
                    Task {
                        for (i, urlStr) in allBackdrops.enumerated() {
                            await saveImage(from: urlStr, label: "обложка \(i + 1)")
                        }
                    }
                } label: {
                    Label("Сохранить все (\(allBackdrops.count))", systemImage: "square.and.arrow.down.on.square.fill")
                }

                Divider()

                ForEach(Array(allBackdrops.enumerated()), id: \.offset) { idx, urlStr in
                    Button {
                        Task { await saveImage(from: urlStr, label: "обложка \(idx + 1)") }
                    } label: {
                        if idx == currentIndex {
                            Label("Обложка \(idx + 1) (текущая)", systemImage: "checkmark.circle.fill")
                        } else {
                            Label("Обложка \(idx + 1)", systemImage: "photo")
                        }
                    }
                }
            } label: {
                Label("Выбрать из всех обложек", systemImage: "photo.stack")
            }
        }

        Button {
            Task { await saveImage(from: details.displayPosterUrl, label: "постер") }
        } label: {
            Label("Сохранить постер", systemImage: "photo")
        }

        if details.displayLogoUrl != nil {
            Button {
                Task { await saveImage(from: details.displayLogoUrl, label: "логотип") }
            } label: {
                Label("Сохранить логотип", systemImage: "text.below.photo")
            }
        }

        if AuthRepository.shared.isAdmin {
            Divider()
            Button {
                showArtworkPickerSheet = true
            } label: {
                Label("Настроить оформление", systemImage: "paintbrush.fill")
            }
        }

        Divider()

        Button {
            shareImages(posterUrl: details.displayPosterUrl, backdropUrl: activeBackdrop)
        } label: {
            Label("Поделиться", systemImage: "square.and.arrow.up")
        }
    }

    @ViewBuilder
    private func backdropContextMenuPreview(for details: MediaDetailsDto) -> some View {
        let activeBackdrop = currentBackdropUrl(for: details)
        AsyncCachedImage(url: URL(string: activeBackdrop ?? details.displayPosterUrl ?? ""),
                         fallbackUrl: URL(string: details.displayPosterUrl ?? "")) {
            Rectangle().fill(Color.gray.opacity(0.3)).frame(width: 300, height: 200)
        } content: { image in
            Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                .frame(width: 300, height: 200).clipped()
        } fallback: {
            Rectangle().fill(Color.gray.opacity(0.3)).frame(width: 300, height: 200)
        }
    }

    @AppStorage("hasSeenSourceSelectionTooltip") private var hasSeenSourceSelectionTooltip = false
    @AppStorage("showOriginalTitle") private var showOriginalTitle = true
    @State private var showTooltip = false

    private var detailsBaseBackgroundColor: UIColor {
        UIColor.systemBackground.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
    }

    private var effectiveBackgroundColor: Color {
        let background = detailsBaseBackgroundColor
        if let dominant = dominantBackdropColor ?? dominantPosterColor {
            return Color(dominant.blended(with: background, fraction: 0.35))
        } else {
            return Color(background)
        }
    }

    private static let dominantColorCache: NSCache<NSString, UIColor> = {
        let cache = NSCache<NSString, UIColor>()
        cache.countLimit = 64
        return cache
    }()

    private func fetchAverageColor(from url: URL?) async -> UIColor? {
        guard let url else { return nil }
        let key = url.absoluteString

        // 1. Проверяем ограниченный кеш уже вычисленных цветов
        if let cachedColor = Self.dominantColorCache.object(forKey: key as NSString) {
            return cachedColor
        }

        // 2. Проверяем наличие UIImage в оперативной памяти (мгновенно, без сети!)
        let effectiveUrl = ImageCache.resolveEffectiveUrl(url)
        if let ramImage = ImageCache.shared.image(forKey: key) ?? effectiveUrl.flatMap({ ImageCache.shared.image(forKey: $0.absoluteString) }) {
            let avg = await Task.detached(priority: .utility) { ramImage.averageColor }.value
            if let avg {
                Self.dominantColorCache.setObject(avg, forKey: key as NSString)
                return avg
            }
        }

        // 3. Если hero-изображение уже загружается в ImageCache — переиспользуем тот же запрос (0 лишних HTTP-запросов)
        if let effectiveUrl,
           let inFlightImage = await ImageCache.shared.existingInFlightImage(for: effectiveUrl, maxPixelSize: 1440) {
            guard !Task.isCancelled else { return nil }
            let avg = await Task.detached(priority: .utility) { inFlightImage.averageColor }.value
            if let avg {
                Self.dominantColorCache.setObject(avg, forKey: key as NSString)
                return avg
            }
        }

        // 4. Иначе скачиваем лёгкую миниатюру w300 (~15 КБ) вместо повторного 4K /original/
        let sampleUrl = ImageProxyURLRewriter.colorSampleURL(
            from: url,
            activeImagesBaseURL: MoviesApi.activeImagesBaseURL
        ) ?? effectiveUrl ?? url
        guard let sampleImage = await ImageCache.shared.loadImage(
            url: sampleUrl,
            resolveEffective: false,
            cachePolicy: .returnCacheDataElseLoad,
            maxPixelSize: 64,
            allowRetry: false,
            storeInMemory: false
        ) else {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        let avg = await Task.detached(priority: .utility) { sampleImage.averageColor }.value
        if let avg {
            Self.dominantColorCache.setObject(avg, forKey: key as NSString)
        }
        return avg
    }

    private func preloadAllBackdropColors(for details: MediaDetailsDto) {
        backdropColorPreloadTask?.cancel()
        let secondaryUrls = Array(details.displayBackdropUrls.dropFirst().prefix(4))
        guard !secondaryUrls.isEmpty else { return }
        backdropColorPreloadTask = Task(priority: .utility) {
            // Даем 1.5 секунды приоритета плавной анимации перехода на экран
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            for urlStr in secondaryUrls {
                guard !Task.isCancelled else { return }
                if let url = URL(string: urlStr) {
                    _ = await fetchAverageColor(from: url)
                }
            }
        }
    }

    private func preloadDominantColor(for details: MediaDetailsDto) async {
        let heroBackdropUrl = (details.displayBackdropUrls.first ?? details.previewBackdropUrl).flatMap(URL.init(string:))
        let posterUrl = details.displayPosterUrl.flatMap(URL.init(string:))
        async let backdropColor = fetchAverageColor(from: heroBackdropUrl)
        async let posterColor = fetchAverageColor(from: posterUrl)
        
        let (backdrop, poster) = await (backdropColor, posterColor)
        
        if Task.isCancelled { return }
        
        await MainActor.run {
            withAnimation(.easeInOut(duration: 0.25)) {
                self.dominantBackdropColor = backdrop
                self.dominantPosterColor = poster
            }
        }
    }
    
    @State private var isLogoAtTop: Bool = false
    @State private var isSavingImage: Bool = false
    @State private var backdropPrefetchTask: Task<Void, Never>? = nil
    @State private var backdropColorPreloadTask: Task<Void, Never>? = nil
    @Namespace private var actorTransitionNamespace
    @Namespace private var crewTransitionNamespace
    
    var body: some View {
        ZStack {
            detailsContent
        }
            .geometryGroup()
            .optionalZoomNavigationTransition(
                sourceID: navigationTransitionID,
                in: navigationTransitionNamespace
            )
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    if let details = viewModel.details {
                        RemoteLogoView(
                            url: details.displayLogoUrl.flatMap { $0.isEmpty ? nil : URL(string: $0) },
                            fallbackTitle: details.title ?? details.originalTitle ?? "Без названия",
                            alignment: .center,
                            isTopBar: true
                        )
                        .frame(maxWidth: 220, maxHeight: 32)
                        .opacity(isLogoAtTop ? 1.0 : 0.0)
                        .scaleEffect(isLogoAtTop ? 1.0 : 0.85, anchor: .center)
                        .blur(radius: isLogoAtTop ? 0 : 8)
                        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: isLogoAtTop)
                        .allowsHitTesting(false)
                    }
                }

                // Upcoming titles keep their premiere/countdown slot,
                // so their favorite action remains in the navigation bar.
                if viewModel.details?.isUnreleased == true {
                    ToolbarItem(placement: .topBarTrailing) {
                        favoriteToolbarButton
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        guard viewModel.details != nil else { return }
                        showShareToFriendSheet = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.primary)
                            .glassForeground()
                    }
                    .tint(.primary)
                    .accessibilityLabel("Поделиться фильмом")
                    .accessibilityIdentifier("details.share")
                }
            }
            .task {
                await viewModel.loadDetails(id: movieId, type: mediaType, studio: initialStudio)
                await MoviesApi.shared.loadRemoteConfigIfNeeded()
            }
            .task(id: viewModel.details?.id) {
                guard let details = viewModel.details else { return }
                selectedBackdropIndex = 0
                backdropPrefetchTask?.cancel()
                let nextBackdrops = Array(details.displayBackdropUrls.dropFirst().prefix(2)).compactMap { URL(string: $0) }
                backdropPrefetchTask = ImageCache.prefetch(urls: nextBackdrops)
                preloadAllBackdropColors(for: details)
                await preloadDominantColor(for: details)
            }
            .onReceive(NotificationCenter.default.publisher(for: .mediaArtworkOverridesDidChange)) { _ in
                guard let details = viewModel.details else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    selectedBackdropIndex = 0
                }
                backdropPrefetchTask?.cancel()
                let nextBackdrops = Array(details.displayBackdropUrls.dropFirst().prefix(2)).compactMap { URL(string: $0) }
                backdropPrefetchTask = ImageCache.prefetch(urls: nextBackdrops)
                preloadAllBackdropColors(for: details)
                Task {
                    await preloadDominantColor(for: details)
                }
            }
            .onChange(of: selectedBackdropIndex) { _, newIndex in
                guard !isAnyModalPresented else { return }
                guard let details = viewModel.details else { return }
                let urls = details.displayBackdropUrls
                guard newIndex >= 0 && newIndex < urls.count else { return }
                Task {
                    if let newColor = await fetchAverageColor(from: URL(string: urls[newIndex])) {
                        await MainActor.run {
                            withAnimation(.easeInOut(duration: 0.6)) {
                                self.dominantBackdropColor = newColor
                            }
                        }
                    }
                }
            }
            .onAppear {
                NotificationCenter.default.post(name: NSNotification.Name("SlooshMainPlayerWillStart"), object: nil)
                if !hasSeenSourceSelectionTooltip {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        showTooltip = true
                    }
                }
            }
            .onChange(of: showTooltip) { _, newValue in
                if !newValue {
                    hasSeenSourceSelectionTooltip = true
                }
            }
            .sheet(isPresented: $showSourceSheet, onDismiss: {
                sourceFetchTask?.cancel()
                sourceFetchTask = nil
                sourceSheetTitle = ""
                sourceSheetSeason = nil
                sourceSheetEpisode = nil
                viewModel.resetSourceSheet()
                if pendingPlayerLaunch {
                    pendingPlayerLaunch = false
                    DispatchQueue.main.async {
                        AppDiagnostics.shared.recordPlayerStage(.presenting)
                        showPlayer = true
                    }
                }
            }) {
                SourceSelectionView(
                    mode: sourceSheetMode,
                    isLoading: viewModel.isFetchingSources || !viewModel.hasFinishedSourceFetch,
                    source1Result: viewModel.sourceResultWrapper?.allohaResult,
                    source2Result: viewModel.sourceResultWrapper?.collapsResult,
                    kpId: viewModel.sourceResultWrapper?.kpId,
                    details: viewModel.details,
                    fallbackTitle: sourceSheetTitle,
                    initialSeason: sourceSheetSeason,
                    initialEpisode: sourceSheetEpisode
                ) { translation, season, episode, quality, source, subs, headers in
                    let effectiveWrapper = viewModel.sourceResultWrapper
                    if sourceSheetMode == .play {
                        AppDiagnostics.shared.recordPlayerStage(.selected)
                        let effectiveKp = ((effectiveWrapper?.kpId ?? 0) > 0 ? effectiveWrapper?.kpId : nil)
                            ?? viewModel.details?.ids?.kp
                            ?? viewModel.details?.externalIds?.kp
                        let effectiveTmdb = viewModel.details?.externalIds?.tmdb
                            ?? viewModel.details?.ids?.tmdb
                            ?? Int(viewModel.details?.id ?? "")
                        let resolvedKey = PreparedSourceCatalog.resolveMediaKey(kpId: effectiveKp, details: viewModel.details)

                        playerKpId = effectiveKp
                        playerTmdbId = effectiveTmdb
                        playerMediaKey = resolvedKey
                        playerSeason = season
                        playerEpisode = episode
                        playerQuality = quality
                        
                        if source == .source2, let collaps = effectiveWrapper?.collapsResult {
                            playerStreamSource = .source2
                            playerEpisodeSubtitles = collaps.episodeSubtitles
                            playerSeriesResult = collaps.apiResult
                            playerVoices = collaps.apiResult.allTranslationNames
                            playerSubtitles = subs
                            playerCustomHeaders = headers
                            playerBackupAllohaResult = effectiveWrapper?.allohaResult
                            playerBackupCollapsResult = nil
                        } else if let alloha = effectiveWrapper?.allohaResult {
                            playerStreamSource = .source1
                            playerEpisodeSubtitles = [:]
                            playerSeriesResult = alloha
                            playerVoices = alloha.allTranslationNames
                            playerSubtitles = subs
                            playerCustomHeaders = nil
                            playerBackupAllohaResult = nil
                            playerBackupCollapsResult = effectiveWrapper?.collapsResult
                        }
                        
                        selectedIframeUrl = translation.iframeUrl.isEmpty ? nil : translation.iframeUrl
                        playerVoiceover = translation.name
                        playerStreamUrl = (source == .source2 && translation.streamUrl?.isEmpty == false) ? translation.streamUrl : nil
                        
                        pendingPlayerLaunch = true
                        showSourceSheet = false
                    } else {
                        if let details = viewModel.details {
                            let directUrl = (source == .source2) ? ((translation.streamUrl?.isEmpty == false) ? translation.streamUrl : nil) : nil
                            let headers = (source == .source2) ? CollapsRepository.streamHeaders : nil
                            let voices: [String] = {
                                if source == .source2, let collaps = effectiveWrapper?.collapsResult {
                                    return collaps.apiResult.allTranslationNames
                                }
                                if let alloha = effectiveWrapper?.allohaResult {
                                    return alloha.allTranslationNames
                                }
                                return []
                            }()
                            DownloadManager.shared.startDownload(
                                details: details,
                                season: season,
                                episode: episode,
                                translation: translation,
                                preferredQuality: quality,
                                directStreamUrl: directUrl,
                                customHeaders: headers,
                                availableVoices: voices
                            )
                        }
                        showSourceSheet = false
                    }
                }
                .presentationDetents([.fraction(0.62)])
                .environment(\.colorScheme, .dark)
                .preferredColorScheme(.dark)
            }
            .fullScreenCover(isPresented: $showPlayer, onDismiss: {
                showPlayer = false
                AppDelegate.lockToPortrait()
                selectedIframeUrl = nil
                directPlaybackTitle = nil
                playerKpId = nil
                playerTmdbId = nil
                playerMediaKey = nil
                playerSeason = nil
                playerEpisode = nil
                playerVoiceover = nil
                playerStreamUrl = nil
                playerVoices = []
                playerSubtitles = []
                playerQuality = nil
                playerSeriesResult = nil
                playerCustomHeaders = nil
                playerStreamSource = .source1
                playerEpisodeSubtitles = [:]
                playerBackupAllohaResult = nil
                playerBackupCollapsResult = nil
            }) {
                if let details = viewModel.details {
                    let fallbackTitle = directPlaybackTitle ?? details.title ?? details.originalTitle ?? ""
                    if let iframeUrl = selectedIframeUrl {
                        PlayerView(
                            iframeUrl: iframeUrl,
                            fallbackTitle: fallbackTitle,
                            kpId: playerKpId,
                            season: playerSeason,
                            episode: playerEpisode,
                            selectedVoiceover: playerVoiceover,
                            directStreamUrl: playerStreamUrl,
                            voices: playerVoices,
                            subtitles: playerSubtitles,
                            initialQuality: playerQuality,
                            seriesResult: playerSeriesResult,
                            customHeaders: playerCustomHeaders,
                            mediaKey: playerMediaKey,
                            tmdbId: playerTmdbId,
                            posterUrl: details.displayPosterUrl,
                            backdropUrl: details.displayBackdropUrl ?? details.displayPosterUrl,
                            logoUrl: details.displayLogoUrl,
                            streamSource: playerStreamSource,
                            episodeSubtitles: playerEpisodeSubtitles,
                            backupAllohaResult: playerBackupAllohaResult,
                            backupCollapsResult: playerBackupCollapsResult
                        )
                        .environment(\.colorScheme, .dark)
                        .preferredColorScheme(.dark)
                    } else if let streamUrl = playerStreamUrl {
                        PlayerView(
                            iframeUrl: "",
                            fallbackTitle: fallbackTitle,
                            kpId: playerKpId,
                            season: playerSeason,
                            episode: playerEpisode,
                            selectedVoiceover: playerVoiceover,
                            directStreamUrl: streamUrl,
                            voices: playerVoices,
                            subtitles: playerSubtitles,
                            initialQuality: playerQuality,
                            seriesResult: playerSeriesResult,
                            customHeaders: playerCustomHeaders,
                            mediaKey: playerMediaKey,
                            tmdbId: playerTmdbId,
                            posterUrl: details.displayPosterUrl,
                            backdropUrl: details.displayBackdropUrl ?? details.displayPosterUrl,
                            logoUrl: details.displayLogoUrl,
                            streamSource: playerStreamSource,
                            episodeSubtitles: playerEpisodeSubtitles,
                            backupAllohaResult: playerBackupAllohaResult,
                            backupCollapsResult: playerBackupCollapsResult
                        )
                        .environment(\.colorScheme, .dark)
                        .preferredColorScheme(.dark)
                    } else {
                        ZStack {
                            Color.black.ignoresSafeArea()
                            AppEmptyStateView(
                                icon: "film",
                                title: "Видео не найдено",
                                description: "Не удалось получить ссылку для воспроизведения",
                                action: .init(label: "Закрыть", style: .glass) {
                                    showPlayer = false
                                }
                            )
                        }
                        .environment(\.colorScheme, .dark)
                        .preferredColorScheme(.dark)
                    }
                }
            }
        .alert("Удалить фильм?", isPresented: $showDeleteMovieAlert) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                if let movie = movieToDelete {
                    DownloadManager.shared.deleteDownload(id: movie.id)
                }
            }
        } message: {
            Text("Вы действительно хотите удалить этот фильм из памяти устройства?")
        }
        .autoRetryOnReconnect(when: viewModel.details == nil && !viewModel.isLoading) {
            await viewModel.loadDetails(id: movieId, type: mediaType, force: true, studio: initialStudio)
        }
        .onDisappear {
            sourceFetchTask?.cancel()
            sourceFetchTask = nil
            backdropPrefetchTask?.cancel()
            backdropPrefetchTask = nil
            backdropColorPreloadTask?.cancel()
            backdropColorPreloadTask = nil
            viewModel.cancelPendingDetailWork()
        }
        .sheet(item: activeOuterSheet, onDismiss: {
            if let pending = pendingDirectPlayerConfig {
                pendingDirectPlayerConfig = nil
                DispatchQueue.main.async {
                    directPlaybackTitle = pending.title
                    selectedIframeUrl = pending.iframeUrl
                    playerKpId = pending.kpId
                    playerTmdbId = pending.tmdbId
                    playerMediaKey = pending.mediaKey
                    playerSeason = pending.season
                    playerEpisode = pending.episode
                    playerVoiceover = pending.voiceover
                    playerStreamUrl = pending.streamUrl
                    playerVoices = pending.voices
                    playerSubtitles = pending.subtitles
                    playerQuality = pending.quality
                    playerSeriesResult = pending.seriesResult
                    playerCustomHeaders = pending.customHeaders
                    playerStreamSource = pending.source
                    playerEpisodeSubtitles = pending.episodeSubtitles
                    playerBackupAllohaResult = pending.backupAllohaResult
                    playerBackupCollapsResult = pending.backupCollapsResult
                    AppDiagnostics.shared.recordPlayerStage(.presenting)
                    showPlayer = true
                }
            }
        }) { sheet in
            switch sheet {
            case .shareToFriend:
                if let details = viewModel.details {
                    ShareToFriendSheet(movie: details)
                        .environment(\.colorScheme, .dark)
                        .preferredColorScheme(.dark)
                }
            case .trailer(let trailer):
                TrailerPlayerSheetView(trailer: trailer)
                    .environment(\.colorScheme, .dark)
                    .preferredColorScheme(.dark)
            case .directPlay(let movie):
                HomeDirectPlayWrapper(
                    movieId: movie.id,
                    fallbackTitle: movie.title ?? movie.name ?? movie.originalTitle ?? "",
                    initialKpId: movie.externalIds?.kp
                ) { config in
                    pendingDirectPlayerConfig = config
                    directPlaybackMovie = nil
                }
            case .artworkPicker:
                if let details = viewModel.details {
                    MediaArtworkPickerSheet(details: details)
                }
            }
        }

        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
    }



    private func handlePlayAction(details: MediaDetailsDto) {
        SlooshHaptics.action()

        let kpId = details.ids?.kp ?? details.externalIds?.kp ?? 0
        let tmdbId = details.externalIds?.tmdb ?? details.ids?.tmdb ?? Int(details.id ?? "")
        let imdbId = details.externalIds?.imdb ?? details.ids?.imdb
        let title = details.title ?? details.originalTitle ?? ""
        guard kpId > 0 || (tmdbId ?? 0) > 0 || imdbId != nil || !title.isEmpty else { return }

        let isTv = details.type?.lowercased() == "tv" || details.type?.lowercased() == "serial" || details.type?.lowercased() == "series" || (details.seasons != nil && !details.seasons!.isEmpty)

        sourceSheetSourceID = "playBtn"
        sourceSheetTitle = title
        sourceSheetSeason = nil
        sourceSheetEpisode = nil
        sourceSheetMode = .play
        viewModel.prepareSourceSheet(kpId: kpId, tmdbId: tmdbId, isTv: isTv)
        showSourceSheet = true

        sourceFetchTask?.cancel()
        sourceFetchTask = Task {
            await viewModel.fetchSources(
                kpId: kpId,
                tmdbId: tmdbId,
                imdbId: imdbId,
                title: sourceSheetTitle,
                originalTitle: details.originalTitle,
                year: details.year,
                isTv: isTv
            )
        }
    }

    private func handleEpisodeSelection(details: MediaDetailsDto, season: Int, episode: Int) {
        let kpId = details.ids?.kp ?? details.externalIds?.kp ?? 0
        let tmdbId = details.externalIds?.tmdb ?? details.ids?.tmdb ?? Int(details.id ?? "")
        let imdbId = details.externalIds?.imdb ?? details.ids?.imdb
        let title = details.title ?? details.originalTitle ?? ""
        guard kpId > 0 || (tmdbId ?? 0) > 0 || imdbId != nil || !title.isEmpty else { return }

        PlaybackProgressStore.shared.saveLastPlayed(
            kpId: kpId > 0 ? kpId : (tmdbId ?? 0),
            season: season,
            episode: episode
        )

        sourceSheetSourceID = "playBtn"
        sourceSheetTitle = title
        sourceSheetSeason = season
        sourceSheetEpisode = episode
        sourceSheetMode = .play
        viewModel.prepareSourceSheet(kpId: kpId, tmdbId: tmdbId, isTv: true)
        showSourceSheet = true

        sourceFetchTask?.cancel()
        sourceFetchTask = Task {
            await viewModel.fetchSources(
                kpId: kpId,
                tmdbId: tmdbId,
                imdbId: imdbId,
                title: sourceSheetTitle,
                originalTitle: details.originalTitle,
                year: details.year,
                isTv: true
            )
        }
    }

    @ViewBuilder
    private func playAndDownloadRow(for details: MediaDetailsDto) -> some View {
        if details.isUnreleased {
            PremiereCampaignSlot(details: details, mediaType: mediaType) {
                unreleasedButton(for: details)
            }
        } else {
            HStack(spacing: DetailsHeroActionMetrics.spacing) {
                DetailsHeroDownloadButton(details: details) { item in
                    handleDownloadAction(details: details, item: item)
                }
                playButton(for: details)
                    .tooltip(text: "Нажмите для выбора перевода", isVisible: $showTooltip, isTailTop: false)
                favoriteButton()
            }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .contain)
        }
    }

    private func unreleasedButton(for details: MediaDetailsDto) -> some View {
        let labelText: String = {
            if let dateStr = details.formattedReleaseDate {
                return "Премьера: \(dateStr)"
            }
            return "Скоро в кино"
        }()
        
        return HStack(spacing: 8) {
            Image(systemName: "calendar.badge.clock")
                .font(.system(size: 17, weight: .semibold))
            Text(labelText)
                .font(.system(size: 16, weight: .bold))
        }
        .foregroundStyle(Color.primary.opacity(0.85))
        .padding(.horizontal, 22)
        .frame(height: 50)
        .glassEffect(.regular, in: .capsule)
        .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 3)
    }


    private var buttonAmbientTintColor: Color {
        if let dominant = dominantBackdropColor ?? dominantPosterColor {
            return Color(uiColor: dominant)
        } else {
            return effectiveBackgroundColor
        }
    }

    private func playButton(for details: MediaDetailsDto) -> some View {
        DetailsHeroButton(isPrimary: true) {
            handlePlayAction(details: details)
        } label: {
            Image(systemName: "play.fill")
                .font(.system(size: 34, weight: .semibold))
                // Centered rather than the previous +2pt rightward offset.
                // DetailsHeroButton uses this symbol as an alpha cutout.
        }
        .accessibilityLabel("Смотреть")
        .accessibilityHint("Выбрать озвучку и качество")
        .accessibilityIdentifier("details.play")
    }

    private func favoriteButton(inNavigationBar: Bool = false) -> some View {
        DetailsHeroButton(size: inNavigationBar ? 44 : nil, usesGlass: inNavigationBar) {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                viewModel.toggleFavorite()
            }
        } label: {
            Image(systemName: viewModel.isFavorite ? "heart.fill" : "heart")
                .font(.system(size: inNavigationBar ? 20 : 22, weight: .semibold))
                .foregroundStyle(.white)
                .symbolEffect(.bounce, value: viewModel.isFavorite)
        }
        .accessibilityLabel(viewModel.isFavorite ? "Убрать из избранного" : "Добавить в избранное")
        .accessibilityValue(viewModel.isFavorite ? "В избранном" : "Не в избранном")
        .accessibilityIdentifier("details.favorite")
    }

    private var favoriteToolbarButton: some View {
        Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                viewModel.toggleFavorite()
            }
        } label: {
            Image(systemName: viewModel.isFavorite ? "heart.fill" : "heart")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.primary)
                .glassForeground()
                .symbolEffect(.bounce, value: viewModel.isFavorite)
        }
        .tint(.primary)
        .accessibilityLabel(viewModel.isFavorite ? "Убрать из избранного" : "Добавить в избранное")
        .accessibilityValue(viewModel.isFavorite ? "В избранном" : "Не в избранном")
        .accessibilityIdentifier("details.favorite")
    }

    private func handleDownloadAction(details: MediaDetailsDto, item: DownloadItem?) {
        SlooshHaptics.action()
        
        sourceSheetSourceID = "downloadBtn"
        
        if let item = item {
            switch item.status {
            case .downloading, .pending:
                DownloadManager.shared.pauseDownload(id: item.id)
            case .paused:
                DownloadManager.shared.resumeDownload(id: item.id)
            case .completed:
                movieToDelete = item
                showDeleteMovieAlert = true
            case .failed:
                startDownloadWithPreferredTranslation(details: details, season: nil, episode: nil)
            }
        } else {
            startDownloadWithPreferredTranslation(details: details, season: nil, episode: nil)
        }
    }

    private func startDownloadWithPreferredTranslation(details: MediaDetailsDto, season: Int?, episode: Int?) {
        let kpId = details.ids?.kp ?? details.externalIds?.kp ?? 0
        let tmdbId = details.externalIds?.tmdb ?? details.ids?.tmdb ?? Int(details.id ?? "")
        let imdbId = details.externalIds?.imdb ?? details.ids?.imdb
        let title = details.title ?? details.originalTitle ?? ""
        guard kpId > 0 || (tmdbId ?? 0) > 0 || imdbId != nil || !title.isEmpty else { return }
        
        sourceSheetTitle = title
        sourceSheetMode = .download
        let isTv = (season != nil && season! > 0) || (episode != nil && episode! > 0) || details.type?.lowercased() == "tv" || details.type?.lowercased() == "serial" || details.type?.lowercased() == "series" || (details.seasons != nil && !details.seasons!.isEmpty)
        viewModel.prepareSourceSheet(kpId: kpId, tmdbId: tmdbId, isTv: isTv)
        showSourceSheet = true

        sourceFetchTask?.cancel()
        sourceFetchTask = Task {
            await viewModel.fetchSources(
                kpId: kpId,
                tmdbId: tmdbId,
                imdbId: imdbId,
                title: sourceSheetTitle,
                originalTitle: details.originalTitle,
                year: details.year,
                isTv: isTv
            )
        }
    }

    private var detailsContent: some View {
        Group {
            if verticalSizeClass == .compact {
                landscapeDetailsContent
            } else {
                portraitDetailsContent
            }
        }
    }

    // MARK: - Image Saving & Sharing

    @MainActor
    private func saveImage(from urlString: String?, label: String) async {
        guard let urlString, let rawUrl = URL(string: urlString) else { return }
        let effectiveUrl = ImageCache.resolveEffectiveUrl(rawUrl) ?? rawUrl
        isSavingImage = true
        defer { isSavingImage = false }

        do {
            let image: UIImage
            if let cached = ImageCache.shared.image(forKey: effectiveUrl.absoluteString) {
                image = cached
            } else {
                var request = URLRequest(url: effectiveUrl, cachePolicy: .returnCacheDataElseLoad)
                request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                let (data, _) = try await ImageCache.session.data(for: request)
                guard let decoded = UIImage(data: data) else {
                    ToastManager.shared.show(title: "Не удалось загрузить \(label)", icon: "xmark.circle")
                    return
                }
                image = decoded
            }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                ToastManager.shared.show(title: "Нет доступа к Фото", icon: "lock")
                return
            }
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }
            ToastManager.shared.show(title: "Сохранено в Фото", icon: "checkmark.circle.fill")
        } catch {
            ToastManager.shared.show(title: "Ошибка: \(label) не сохранён", icon: "xmark.circle")
        }
    }

    private func shareImages(posterUrl: String?, backdropUrl: String?) {
        var items: [Any] = []
        let candidates = [backdropUrl, posterUrl].compactMap { $0 }.compactMap(URL.init(string:))
        for rawUrl in candidates {
            let effectiveUrl = ImageCache.resolveEffectiveUrl(rawUrl) ?? rawUrl
            if let cached = ImageCache.shared.image(forKey: effectiveUrl.absoluteString) {
                items.append(cached)
                break
            }
            if let data = URLCache.shared.cachedResponse(for: URLRequest(url: effectiveUrl))?.data,
               let img = UIImage(data: data) {
                items.append(img)
                break
            }
        }
        if items.isEmpty {
            if let str = backdropUrl ?? posterUrl,
               let raw = URL(string: str) {
                items.append((ImageCache.resolveEffectiveUrl(raw) ?? raw).absoluteString)
            }
        }
        guard !items.isEmpty else { return }

        let av = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first,
           let rootVC = windowScene.windows.first(where: { $0.isKeyWindow })?.rootViewController {
            var topVC = rootVC
            while let presented = topVC.presentedViewController { topVC = presented }
            av.popoverPresentationController?.sourceView = topVC.view
            topVC.present(av, animated: true)
        }
    }

    private var portraitDetailsContent: some View {
        GeometryReader { outerGeometry in
            let topInset = outerGeometry.safeAreaInsets.top
            let triggerY = max(72, topInset - 12)

            ScrollView {
                VStack(spacing: 0) {
                    if viewModel.isLoading && viewModel.details == nil {
                        DetailsSkeletonView(backgroundColor: effectiveBackgroundColor, topInset: topInset)
                            .transition(.opacity)
                    } else if let details = viewModel.details {
                        // Stretchy Backdrop
                        let baseHeight: CGFloat = 365

                        GeometryReader { geometry in
                            let minY = geometry.frame(in: .global).minY
                            let pullDown = max(0, minY - topInset)
                            let height = baseHeight + pullDown
                            let offset = -topInset - pullDown
                            let isHeaderVisible = minY > (topInset - 250)

                            BackdropCarouselView(
                                urls: details.displayBackdropUrls,
                                fallbackUrl: URL(string: details.displayPosterUrl ?? ""),
                                width: geometry.size.width,
                                height: height,
                                selectedIndex: $selectedBackdropIndex,
                                timerProgress: $backdropTimerProgress,
                                isHeaderVisible: isHeaderVisible,
                                isPaused: isBackdropPaused
                            )
                            .offset(y: offset)
                        }
                        .frame(height: max(120, baseHeight - topInset))
                        .contextMenu {
                            backdropContextMenu(for: details)
                        } preview: {
                            backdropContextMenuPreview(for: details)
                        }

                        VStack(alignment: .center, spacing: 12) {
                            BackdropPageIndicator(
                                count: details.displayBackdropUrls.count,
                                selectedIndex: $selectedBackdropIndex,
                                progress: backdropTimerProgress,
                                isAutoAdvance: autoAdvanceBackdrops && !isAnyModalPresented
                            )

                            RemoteLogoView(
                                url: details.displayLogoUrl.flatMap { $0.isEmpty ? nil : URL(string: $0) },
                                fallbackTitle: details.title ?? details.originalTitle ?? "Без названия",
                                alignment: .center
                            )
                            .opacity(isLogoAtTop ? 0.0 : 1.0)
                            .scaleEffect(isLogoAtTop ? 0.85 : 1.0, anchor: .center)
                            .blur(radius: isLogoAtTop ? 8 : 0)
                            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: isLogoAtTop)
                            .padding(.bottom, 8)
                            .background(
                                GeometryReader { geo in
                                    Color.clear
                                        .onChange(of: geo.frame(in: .global).midY) { _, midY in
                                            guard midY != 0 else { return }
                                            let isAtTop = midY < triggerY
                                            if isLogoAtTop != isAtTop {
                                                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                                                    isLogoAtTop = isAtTop
                                                }
                                            }
                                        }
                                        .onAppear {
                                            let midY = geo.frame(in: .global).midY
                                            if midY != 0 {
                                                isLogoAtTop = midY < triggerY
                                            }
                                        }
                                }
                            )

                        if showOriginalTitle, let originalTitle = details.originalTitle, !originalTitle.isEmpty, originalTitle != details.title {
                            Text(originalTitle)
                                .font(.custom(CatalogFallbackTitleStyle.postScriptName, size: 17, relativeTo: .body))
                                .backdropForeground(opacity: 0.65)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal)
                                .padding(.top, -8)
                        }

                        DetailsPrimaryMetadataRow(details: details, alignment: .center)

                        playAndDownloadRow(for: details)
                            .padding(.top, 8)
                            .padding(.bottom, -4)

                        DetailsInfoSection(details: details, backgroundColor: effectiveBackgroundColor, studio: initialStudio)
                            .padding(.top, 20)
                            .padding(.horizontal)

                        if let cast = details.cast, !cast.isEmpty {
                            ActorsSection(cast: cast, namespace: actorTransitionNamespace)
                                .padding(.top, 6)
                        }

                        if let crew = details.crew, !crew.isEmpty {
                            CrewSection(crew: crew, namespace: crewTransitionNamespace)
                                .padding(.top, 6)
                        }

                        if let trailers = details.trailers, !trailers.isEmpty {
                            TrailersSection(trailers: trailers) { trailer in
                                selectedTrailer = trailer
                            }
                            .padding(.top, 6)
                        }

                        if details.type == "tv" {
                            InlineEpisodesSection(viewModel: viewModel, details: details) { season, episode in
                                handleEpisodeSelection(details: details, season: season, episode: episode)
                            }
                            .padding(.top, 6)
                        }

                        if !details.commentsMediaKey.isEmpty {
                            MediaCommentsSection(mediaKey: details.commentsMediaKey)
                                .padding(.top, 6)
                        }

                        if let collection = viewModel.movieCollection ?? details.collection {
                            FranchiseCollectionSection(collection: collection, onDirectPlay: { movie in
                                directPlaybackMovie = movie
                            })
                            .padding(.top, 16)
                        }

                        if let similar = details.similar, !similar.isEmpty {
                            SimilarMediaSection(
                                title: details.type == "tv" ? "Похожие сериалы" : "Похожие фильмы",
                                items: similar,
                                onDirectPlay: { movie in
                                    directPlaybackMovie = movie
                                }
                            )
                            .padding(.top, 16)
                        }

                        if let relatedStudio = viewModel.relatedStudio, let items = relatedStudio.items, !items.isEmpty {
                            RelatedStudioSection(response: relatedStudio, onDirectPlay: { movie in
                                directPlaybackMovie = movie
                            })
                            .padding(.top, 16)
                        }
                    }
                    .offset(y: -25)
                    .padding(.bottom, 28)
                    .transition(.opacity)
                } else {
                    GeometryReader { proxy in
                        AppEmptyStateView.networkError {
                            Task {
                                await viewModel.loadDetails(id: movieId, type: mediaType, force: true, studio: initialStudio)
                            }
                        }
                        .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                    .frame(height: UIScreen.main.bounds.height * 0.75)
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.35), value: viewModel.isLoading)
        }
        .scrollIndicators(.hidden)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .refreshable {
            await viewModel.loadDetails(id: movieId, type: mediaType, force: true, studio: initialStudio)
        }
        }
        .background {
            effectiveBackgroundColor
                .animation(.easeInOut(duration: 0.4), value: effectiveBackgroundColor)
                .ignoresSafeArea()
        }
    }

    private var landscapeDetailsContent: some View {
        GeometryReader { outerGeometry in
            let topInset = outerGeometry.safeAreaInsets.top
            let triggerY = max(56, topInset - 8)

            ScrollView {
                VStack(spacing: 0) {
                    if viewModel.isLoading && viewModel.details == nil {
                        DetailsSkeletonView(backgroundColor: effectiveBackgroundColor, topInset: topInset)
                            .transition(.opacity)
                    } else if let details = viewModel.details {
                        let baseHeight: CGFloat = 280
                        
                        GeometryReader { geometry in
                            let minY = geometry.frame(in: .global).minY
                            let pullDown = max(0, minY - topInset)
                            let height = baseHeight + pullDown
                            let offset = -topInset - pullDown
                            let isHeaderVisible = minY > (topInset - 200)

                            BackdropCarouselView(
                                urls: details.displayBackdropUrls,
                                fallbackUrl: URL(string: details.displayPosterUrl ?? ""),
                                width: geometry.size.width,
                                height: height,
                                selectedIndex: $selectedBackdropIndex,
                                timerProgress: $backdropTimerProgress,
                                isHeaderVisible: isHeaderVisible,
                                isPaused: isBackdropPaused
                            )
                            .offset(y: offset)
                        }
                        .frame(height: max(100, baseHeight - topInset))
                        .contextMenu {
                            backdropContextMenu(for: details)
                        } preview: {
                            backdropContextMenuPreview(for: details)
                        }

                        VStack(spacing: 0) {
                            VStack(alignment: .center, spacing: 12) {
                                BackdropPageIndicator(
                                    count: details.displayBackdropUrls.count,
                                    selectedIndex: $selectedBackdropIndex,
                                    progress: backdropTimerProgress,
                                    isAutoAdvance: autoAdvanceBackdrops && !isAnyModalPresented
                                )

                                RemoteLogoView(
                                    url: details.displayLogoUrl.flatMap { $0.isEmpty ? nil : URL(string: $0) },
                                    fallbackTitle: details.title ?? details.originalTitle ?? "Без названия",
                                    alignment: .center
                                )
                                .opacity(isLogoAtTop ? 0.0 : 1.0)
                                .scaleEffect(isLogoAtTop ? 0.85 : 1.0, anchor: .center)
                                .blur(radius: isLogoAtTop ? 8 : 0)
                                .animation(.spring(response: 0.35, dampingFraction: 0.85), value: isLogoAtTop)
                                .padding(.bottom, 8)
                                .background(
                                    GeometryReader { geo in
                                        Color.clear
                                            .onChange(of: geo.frame(in: .global).midY) { _, midY in
                                                guard midY != 0 else { return }
                                                let isAtTop = midY < triggerY
                                                if isLogoAtTop != isAtTop {
                                                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                                                        isLogoAtTop = isAtTop
                                                    }
                                                }
                                            }
                                            .onAppear {
                                                let midY = geo.frame(in: .global).midY
                                                if midY != 0 {
                                                    isLogoAtTop = midY < triggerY
                                                }
                                            }
                                    }
                                )

                                if showOriginalTitle, let originalTitle = details.originalTitle, !originalTitle.isEmpty, originalTitle != details.title {
                                    Text(originalTitle)
                                        .font(.custom(CatalogFallbackTitleStyle.postScriptName, size: 17, relativeTo: .body))
                                        .backdropForeground(opacity: 0.65)
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal)
                                        .padding(.top, -8)
                                }

                                DetailsPrimaryMetadataRow(details: details, alignment: .center)

                                playAndDownloadRow(for: details)
                                    .padding(.top, 8)
                                    .padding(.bottom, -4)

                                DetailsInfoSection(details: details, backgroundColor: effectiveBackgroundColor, studio: initialStudio)
                                    .padding(.top, 20)
                                    .padding(.horizontal)
                            }
                            .frame(maxWidth: 550)
                            .frame(maxWidth: .infinity, alignment: .center)

                            if let cast = details.cast, !cast.isEmpty {
                                ActorsSection(cast: cast, namespace: actorTransitionNamespace)
                                    .padding(.top, 16)
                            }

                            if let crew = details.crew, !crew.isEmpty {
                                CrewSection(crew: crew, namespace: crewTransitionNamespace)
                                    .padding(.top, 16)
                            }

                            if let trailers = details.trailers, !trailers.isEmpty {
                                TrailersSection(trailers: trailers) { trailer in
                                    selectedTrailer = trailer
                                }
                                .padding(.top, 16)
                            }

                            if details.type == "tv" {
                                let paddingVal = max(16, (outerGeometry.size.width - 550) / 2 + 16)
                                InlineEpisodesSection(
                                    viewModel: viewModel,
                                    details: details,
                                    horizontalPadding: paddingVal
                                ) { season, episode in
                                    handleEpisodeSelection(details: details, season: season, episode: episode)
                                }
                                .padding(.top, 16)
                            }

                            if !details.commentsMediaKey.isEmpty {
                                MediaCommentsSection(mediaKey: details.commentsMediaKey)
                                    .padding(.top, 16)
                            }

                            if let collection = viewModel.movieCollection ?? details.collection {
                                FranchiseCollectionSection(collection: collection, onDirectPlay: { movie in
                                    directPlaybackMovie = movie
                                })
                                .padding(.top, 16)
                            }

                            if let similar = details.similar, !similar.isEmpty {
                                SimilarMediaSection(
                                    title: details.type == "tv" ? "Похожие сериалы" : "Похожие фильмы",
                                    items: similar,
                                    onDirectPlay: { movie in
                                        directPlaybackMovie = movie
                                    }
                                )
                                .padding(.top, 16)
                            }

                            if let relatedStudio = viewModel.relatedStudio, let items = relatedStudio.items, !items.isEmpty {
                                RelatedStudioSection(response: relatedStudio, onDirectPlay: { movie in
                                    directPlaybackMovie = movie
                                })
                                .padding(.top, 16)
                            }
                        }
                        .offset(y: -60)
                        .padding(.bottom, 28)
                    } else {
                        GeometryReader { proxy in
                            AppEmptyStateView.networkError {
                                Task {
                                    await viewModel.loadDetails(id: movieId, type: mediaType, force: true, studio: initialStudio)
                                }
                            }
                            .frame(width: proxy.size.width, height: proxy.size.height)
                        }
                        .frame(height: UIScreen.main.bounds.height * 0.75)
                        .transition(.opacity)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .refreshable {
                await viewModel.loadDetails(id: movieId, type: mediaType, force: true, studio: initialStudio)
            }
        }
        .background {
            effectiveBackgroundColor
                .animation(.easeInOut(duration: 0.4), value: effectiveBackgroundColor)
                .ignoresSafeArea()
        }
        .ignoresSafeArea(edges: [.horizontal, .bottom])
    }
}

private struct DetailsSkeletonView: View {
    let backgroundColor: Color
    var topInset: CGFloat = 0
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    
    var body: some View {
        let baseHeight: CGFloat = verticalSizeClass == .compact ? 280 : 365
        
        VStack(spacing: 0) {
            // Backdrop
            Color.clear
                .frame(height: max(120, baseHeight - topInset))
                .overlay(alignment: .top) {
                    PosterShimmerPlaceholder(cornerRadius: 0, surface: .backdrop)
                        .frame(height: baseHeight)
                        .modifier(BackdropFade())
                        .offset(y: -topInset)
                }
            
            VStack(alignment: .center, spacing: 12) {
                // Page indicator placeholder
                HStack(spacing: 5) {
                    PosterShimmerPlaceholder(cornerRadius: .infinity)
                        .frame(width: 20, height: 3)
                    PosterShimmerPlaceholder(cornerRadius: .infinity)
                        .frame(width: 14, height: 3)
                    PosterShimmerPlaceholder(cornerRadius: .infinity)
                        .frame(width: 14, height: 3)
                }
                .padding(.top, 2)

                // Logo/Title placeholder
                PosterShimmerPlaceholder(cornerRadius: 8)
                    .frame(width: 230, height: 36)
                    .padding(.bottom, 8)
                
                // Metadata row placeholder
                HStack(spacing: 8) {
                    // Rating badge
                    PosterShimmerPlaceholder(cornerRadius: 6)
                        .frame(width: 32, height: 20)

                    // Age rating
                    PosterShimmerPlaceholder(cornerRadius: 4)
                        .frame(width: 26, height: 16)

                    // Year
                    PosterShimmerPlaceholder(cornerRadius: 4)
                        .frame(width: 38, height: 16)

                    // Country
                    PosterShimmerPlaceholder(cornerRadius: 4)
                        .frame(width: 64, height: 16)

                    // Duration
                    PosterShimmerPlaceholder(cornerRadius: 4)
                        .frame(width: 56, height: 16)
                }
                
                // Same circular action layout as the loaded hero.
                HStack(spacing: DetailsHeroActionMetrics.spacing) {
                    PosterShimmerPlaceholder(cornerRadius: .infinity)
                        .frame(width: DetailsHeroActionMetrics.secondaryDiameter, height: DetailsHeroActionMetrics.secondaryDiameter)
                    PosterShimmerPlaceholder(cornerRadius: .infinity)
                        .frame(width: DetailsHeroActionMetrics.primaryDiameter, height: DetailsHeroActionMetrics.primaryDiameter)
                    PosterShimmerPlaceholder(cornerRadius: .infinity)
                        .frame(width: DetailsHeroActionMetrics.secondaryDiameter, height: DetailsHeroActionMetrics.secondaryDiameter)
                }
                .padding(.top, 8)
                .padding(.bottom, -4)

                // Info Section placeholder
                VStack(alignment: .leading, spacing: 18) {
                    // Genres
                    VStack(alignment: .leading, spacing: 10) {
                        PosterShimmerPlaceholder(cornerRadius: 4)
                            .frame(width: 70, height: 20)
                        
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 108), spacing: 10)],
                            alignment: .leading,
                            spacing: 8
                        ) {
                            ForEach(0..<3, id: \.self) { _ in
                                PosterShimmerPlaceholder(cornerRadius: 4)
                                    .frame(width: 100, height: 34)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                            }
                        }
                    }
                    
                    // Description
                    VStack(alignment: .leading, spacing: 10) {
                        PosterShimmerPlaceholder(cornerRadius: 4)
                            .frame(width: 95, height: 20)
                        
                        VStack(alignment: .leading, spacing: 7) {
                            PosterShimmerPlaceholder(cornerRadius: 4)
                                .frame(height: 15)
                            PosterShimmerPlaceholder(cornerRadius: 4)
                                .frame(height: 15)
                            PosterShimmerPlaceholder(cornerRadius: 4)
                                .frame(height: 15)
                            PosterShimmerPlaceholder(cornerRadius: 4)
                                .frame(width: 220, height: 15)
                        }
                    }
                }
                .padding(.top, 20)
                .padding(.horizontal)
                .frame(maxWidth: .infinity, alignment: .leading)

                // Actors Section placeholder
                VStack(alignment: .leading, spacing: 12) {
                    PosterShimmerPlaceholder(cornerRadius: 4)
                        .frame(width: 75, height: 18)
                        .padding(.horizontal, 16)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(0..<5) { _ in
                                VStack(spacing: 6) {
                                    PosterShimmerPlaceholder(cornerRadius: .infinity)
                                        .frame(width: 76, height: 76)
                                    PosterShimmerPlaceholder(cornerRadius: 3)
                                        .frame(width: 62, height: 11)
                                    PosterShimmerPlaceholder(cornerRadius: 3)
                                        .frame(width: 46, height: 9)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.top, 16)
                .frame(maxWidth: .infinity, alignment: .leading)

                // Similar Media placeholder
                VStack(alignment: .leading, spacing: 12) {
                    PosterShimmerPlaceholder(cornerRadius: 4)
                        .frame(width: 140, height: 18)
                        .padding(.horizontal, 16)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 14) {
                            ForEach(0..<4) { _ in
                                PosterShimmerPlaceholder(cornerRadius: 12)
                                    .frame(width: 120, height: 180)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.top, 16)
                .frame(maxWidth: .infinity, alignment: .leading)

                Spacer().frame(height: 40)
            }
            .frame(maxWidth: verticalSizeClass == .compact ? 550 : .infinity)
            .frame(maxWidth: .infinity, alignment: .center)
            .offset(y: verticalSizeClass == .compact ? -60 : -25)
        }
        .posterWaveGroup()
    }
}

private struct DetailsPrimaryMetadataRow: View {
    let details: MediaDetailsDto
    var alignment: HorizontalAlignment = .center

    var body: some View {
        HStack(spacing: 8) {
            if let rating = details.ratings?.kp ?? details.ratings?.imdb ?? details.ratings?.tmdb, rating > 0 {
                MediaCardBadge(style: .rating(rating))
            }

            if let ageRating = details.ageRating, !ageRating.isEmpty {
                Text(ageRating)
                    .fontWeight(.bold)
                    .foregroundColor(Color.ageRating(ageRating))
            }

            if let year = details.year, year > 0 {
                Text(String(year))
                    .backdropForeground(opacity: 0.65)
            }

            if let country = details.countries?.first, !country.isEmpty {
                Text(CountryLocalizer.format(country))
                    .backdropForeground(opacity: 0.65)
            }

            if let duration = details.duration, duration > 0 {
                Text("\(duration) мин")
                    .backdropForeground(opacity: 0.65)
            }
        }
        .font(.system(size: 15, weight: .semibold))
        .foregroundColor(.secondary)
        .multilineTextAlignment(alignment == .leading ? .leading : .center)
        .padding(.horizontal, alignment == .center ? 16 : 0)
        .frame(maxWidth: .infinity, alignment: alignment == .center ? .center : .leading)
    }
}

private struct DetailsInfoSection: View {
    let details: MediaDetailsDto
    let backgroundColor: Color
    var studio: StudioBrand? = nil
    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .caption2) private var brandCellWidth: CGFloat = 96
    @ScaledMetric(relativeTo: .caption2) private var genreCellWidth: CGFloat = 108
    @ScaledMetric(relativeTo: .caption2) private var genreArtworkHeight: CGFloat = 38

    private var genreTileWidth: CGFloat { min(max(108, genreCellWidth), 220) }
    private var genreTileHeight: CGFloat { max(44, min(genreArtworkHeight, 90) + 6) }
    @State private var isDescriptionExpanded = false
    @State private var canExpand = false
    @State private var fullHeight: CGFloat = 0
    @State private var visibleHeight: CGFloat = 0

    private var genres: [String] {
        var seen = Set<String>()
        return (details.genres ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    @ViewBuilder
    private func brandGroup(title: String, links: [StudioBrandReference]) -> some View {
        if !links.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .detailHeading()
                    .backdropForeground()
                    .accessibilityAddTraits(.isHeader)

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: min(brandCellWidth, 168)), spacing: 10, alignment: .top)],
                    alignment: .leading,
                    spacing: 8
                ) {
                    ForEach(links) { link in
                        NavigationLink(destination: StudioCatalogView(brand: link.brand)) {
                            StudioBrandDetailLabel(brand: link.brand, title: link.title)
                        }
                        .buttonStyle(.wordmarkPress)
                        .accessibilityLabel(Text(link.title))
                    }
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !genres.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Жанры")
                        .detailHeading()
                        .backdropForeground()
                        .accessibilityAddTraits(.isHeader)

                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: genreTileWidth), spacing: 10)],
                        alignment: .leading,
                        spacing: 8
                    ) {
                        ForEach(genres, id: \.self) { genre in
                            let title = CatalogGenreDiscovery.presentationTitle(for: genre)
                            let category = CatalogGenreDiscovery.wordmark(for: genre)
                            // Keep the exact localized API genre and original
                            // media-type scope; only the label's artwork changes.
                            NavigationLink(destination: GenreCatalogView(genre: genre, mediaType: details.type)) {
                                GenreWordmark(title: title, category: category,
                                              width: genreTileWidth - 8, height: genreTileHeight - 6)
                                    .accessibilityHidden(true)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: genreTileHeight)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.wordmarkPress)
                            .accessibilityLabel(Text(title))
                            .accessibilityHint(Text("Открыть каталог жанра"))
                        }
                    }
                }
            }

            let brandLinks = StudioBrandReference.detailLinks(
                companies: details.productionCompanies ?? [],
                networks: details.networks ?? [],
                fallback: details.identifiedStudio ?? studio
            )
            let companies = brandLinks.filter { !$0.brand.isNetwork }
            let networks = brandLinks.filter { $0.brand.isNetwork }
            brandGroup(title: companies.count == 1 ? "Студия" : "Студии", links: companies)
            brandGroup(title: networks.count == 1 ? "Платформа" : "Платформы", links: networks)

            let budget = details.formattedBudget
            let revenue = details.formattedRevenue
            if budget != nil || revenue != nil {
                VStack(alignment: .leading, spacing: 10) {
                    Text(budget != nil && revenue != nil ? "Бюджет и сборы" : (budget != nil ? "Бюджет" : "Сборы"))
                        .detailHeading()
                        .backdropForeground()

                    HStack(spacing: 8) {
                        if let b = budget {
                            HStack(spacing: 4) {
                                Text("Бюджет:")
                                    .backdropForeground(opacity: 0.65)
                                Text(b)
                                    .fontWeight(.semibold)
                                    .backdropForeground(opacity: 0.85)
                            }
                        }
                        if budget != nil && revenue != nil {
                            Text("•")
                                .foregroundColor(.secondary.opacity(0.6))
                        }
                        if let r = revenue {
                            HStack(spacing: 4) {
                                Text("Сборы:")
                                    .backdropForeground(opacity: 0.65)
                                Text(r)
                                    .fontWeight(.semibold)
                                    .backdropForeground(opacity: 0.85)
                            }
                        }
                    }
                    .font(.system(size: 14))
                }
            }

            if let description = details.description, !description.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Описание")
                        .detailHeading()
                        .backdropForeground()

                    ZStack(alignment: .bottomLeading) {
                        Text(description)
                            .font(.system(size: 15, weight: .regular))
                            .lineSpacing(2)
                            .lineLimit(isDescriptionExpanded ? nil : 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                GeometryReader { geo in
                                    Color.clear
                                        .onAppear {
                                            visibleHeight = geo.size.height
                                            checkTruncation()
                                        }
                                        .onChange(of: geo.size.height) { _, newHeight in
                                            visibleHeight = newHeight
                                            checkTruncation()
                                        }
                                }
                            )
                            .mask(
                                Group {
                                    if canExpand && !isDescriptionExpanded {
                                        LinearGradient(
                                            gradient: Gradient(stops: [
                                                .init(color: .black, location: 0.0),
                                                .init(color: .black, location: 0.4),
                                                .init(color: .clear, location: 1.0)
                                            ]),
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    } else {
                                        Color.black
                                    }
                                }
                            )
                            .backdropForeground(opacity: 0.85)
                    }
                    .background(
                        Text(description)
                            .font(.system(size: 15, weight: .regular))
                            .lineSpacing(2)
                            .lineLimit(nil)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .opacity(0)
                            .allowsHitTesting(false)
                            .background(
                                GeometryReader { geo in
                                    Color.clear
                                        .onAppear {
                                            fullHeight = geo.size.height
                                            checkTruncation()
                                        }
                                        .onChange(of: geo.size.height) { _, newHeight in
                                            fullHeight = newHeight
                                            checkTruncation()
                                        }
                                }
                            )
                    )
                    .animation(.spring(response: 0.35, dampingFraction: 0.8), value: isDescriptionExpanded)

                    if canExpand {
                        Button(action: {
                            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                                isDescriptionExpanded.toggle()
                            }
                        }) {
                            HStack(spacing: 6) {
                                Text(isDescriptionExpanded ? "Свернуть" : "Читать далее")
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 11, weight: .heavy))
                                    .rotationEffect(.degrees(isDescriptionExpanded ? 180 : 0))
                            }
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.white)
                            .glassForeground()
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .glassEffect(.regular.interactive(), in: .capsule)
                            .shadow(color: .black.opacity(0.15), radius: 8, x: 0, y: 4)
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, isDescriptionExpanded ? 12 : -28)
                        .zIndex(1)
                    }
                }
                .onChange(of: details.description) { _, _ in
                    isDescriptionExpanded = false
                    canExpand = false
                }
            }
        }
    }

    private func checkTruncation() {
        if !isDescriptionExpanded {
            canExpand = fullHeight > visibleHeight + 2
        }
    }
}

struct EpisodeDetailsSheetItem: Identifiable {
    let id = UUID()
    let movieId: String
    let season: Int
    let episode: Int
    let meta: TvEpisodeDetailsDto?
    let seasonEpisode: TvSeasonEpisodeDto?
    let fallbackTitle: String
    let isAvailable: Bool

    init(
        movieId: String,
        season: Int,
        episode: Int,
        meta: TvEpisodeDetailsDto? = nil,
        seasonEpisode: TvSeasonEpisodeDto? = nil,
        fallbackTitle: String = "Серия",
        isAvailable: Bool = true
    ) {
        self.movieId = movieId
        self.season = season
        self.episode = episode
        self.meta = meta
        self.seasonEpisode = seasonEpisode
        self.fallbackTitle = fallbackTitle
        self.isAvailable = isAvailable
    }
}

struct EpisodeDetailsSheet: View {
    let item: EpisodeDetailsSheetItem
    var details: MediaDetailsDto? = nil
    var viewModel: DetailsViewModel? = nil
    let onPlay: () -> Void
    let onWatchedToggle: (Bool) -> Void
    
    @State private var isWatched: Bool = false
    @State private var scrollOffset: CGFloat = 0
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var downloadManager = DownloadManager.shared
    
    private var resolvedKpId: Int {
        if let kp = details?.ids?.kp, kp > 0 { return kp }
        if let kp = details?.externalIds?.kp, kp > 0 { return kp }
        if let tmdb = details?.ids?.tmdb, tmdb > 0 { return tmdb }
        if let tmdb = details?.externalIds?.tmdb, tmdb > 0 { return tmdb }
        let clean = item.movieId.replacingOccurrences(of: "kp_", with: "").replacingOccurrences(of: "tmdb_", with: "")
        if let parsed = Int(clean), parsed > 0 { return parsed }
        return 0
    }
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // Still Image (Edge-to-edge)
                    let previewUrl: URL? = {
                        if let still = item.seasonEpisode?.stillPath ?? item.meta?.stillPath, !still.isEmpty {
                            if still.hasPrefix("http") {
                                return URL(string: still)
                            } else {
                                return URL(string: "\(MoviesApi.activeImagesBaseURL)/api/v1/images/tmdb/w500\(still)")
                            }
                        }
                        if let backdrop = details?.previewBackdropUrl ?? details?.displayBackdropUrl ?? details?.backdrop, !backdrop.isEmpty {
                            if backdrop.hasPrefix("http") {
                                return URL(string: backdrop)
                            } else {
                                return URL(string: "\(MoviesApi.activeImagesBaseURL)/api/v1/images/tmdb/w500\(backdrop)")
                            }
                        }
                        return nil
                    }()
                    
                    AsyncCachedImage(
                        url: previewUrl,
                        maxPixelSize: 960,
                        revealStyle: .vignetteMaterialize(cornerRadius: 16)
                    ) {
                        PosterShimmerPlaceholder(cornerRadius: 16, seed: previewUrl?.absoluteString)
                            .aspectRatio(16/9, contentMode: .fill)
                    } content: { image in
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } fallback: {
                        ZStack {
                            LinearGradient(
                                colors: [Color(white: 0.16), Color(white: 0.10)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            Image(systemName: item.isAvailable ? "play.circle.fill" : "calendar.badge.clock")
                                .font(.system(size: 36))
                                .foregroundColor(.white.opacity(0.35))
                        }
                        .aspectRatio(16/9, contentMode: .fill)
                    }
                    .frame(maxWidth: .infinity)
                    .aspectRatio(16/9, contentMode: .fill)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    
                    // Content
                    VStack(alignment: .leading, spacing: 14) {
                        // Title
                        let rawTitle = item.seasonEpisode?.name ?? item.meta?.name ?? (item.episode == 0 ? "Пилотная серия" : item.fallbackTitle)
                        let title: String = {
                            if item.episode == 0 {
                                return rawTitle
                            }
                            return rawTitle.hasPrefix("\(item.episode).") ? rawTitle : "\(item.episode). \(rawTitle)"
                        }()
                        Text(title)
                            .font(.system(size: 22, weight: .bold))
                            .foregroundColor(.primary)
                        
                        // Metadata: Rating & Date
                        HStack(spacing: 12) {
                            let ratingVal: Double? = {
                                if let v = item.seasonEpisode?.voteAverage, v > 0 { return v }
                                if let v = item.meta?.ratings?.tmdb ?? item.meta?.ratings?.imdb, v > 0 { return v }
                                return nil
                            }()
                            if let rating = ratingVal {
                                MediaCardBadge(style: .rating(rating))
                            } else if item.episode == 0 {
                                MediaCardBadge(style: .tag("Пилот"))
                            }
                            
                            let airDate = item.seasonEpisode?.airDate ?? item.meta?.airDate ?? (item.episode == 0 ? (details?.releaseDate) : nil)
                            if let airDate = airDate, !airDate.isEmpty {
                                Text(formatAirDate(airDate))
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(.secondary)
                            }

                            if let duration = item.seasonEpisode?.duration, duration > 0 {
                                Text("\(duration) мин")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.bottom, 2)
                        
                        // Description / Overview
                        let overview = item.seasonEpisode?.overview ?? item.meta?.overview ?? (item.episode == 0 ? (details?.description ?? "Пилотный выпуск сериала.") : nil)
                        if let overview = overview, !overview.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Описание серии")
                                    .font(.system(size: 16, weight: .bold))
                                
                                Text(overview)
                                    .font(.system(size: 15))
                                    .foregroundColor(.primary.opacity(0.85))
                                    .lineSpacing(2)
                            }
                        } else {
                            Text("Описание для этой серии отсутствует.")
                                .font(.system(size: 15))
                                .foregroundColor(.secondary)
                                .italic()
                        }
                        
                        // Bottom action: Play button or Release status
                        if item.isAvailable {
                            HStack(spacing: 12) {
                                Button(action: {
                                    dismiss()
                                    onPlay()
                                }) {
                                    HStack {
                                        Image(systemName: "play.fill")
                                        Text("Смотреть серию")
                                    }
                                    .font(.system(size: 17, weight: .bold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.large)
                                .buttonBorderShape(.capsule)
                                .tint(.primary)
                                .foregroundStyle(Color(UIColor.systemBackground))
                                
                                if let details = details {
                                    let currentDownload = downloadManager.getDownloadItem(kpId: resolvedKpId, season: item.season, episode: item.episode)
                                    Button {
                                        handleEpisodeDownload(kpId: resolvedKpId, details: details, item: currentDownload)
                                    } label: {
                                        ZStack {
                                            switch currentDownload?.status {
                                            case .downloading, .paused:
                                                ZStack {
                                                    Circle()
                                                        .stroke(Color.primary.opacity(0.15), lineWidth: 2)
                                                    Circle()
                                                        .trim(from: 0, to: min(1, max(0, currentDownload?.progress ?? 0)))
                                                        .stroke(Color.slooshAccent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                                        .rotationEffect(.degrees(-90))
                                                    Image(systemName: currentDownload?.status == .paused ? "arrow.down.to.line" : "pause.fill")
                                                        .font(.system(size: 11, weight: .semibold))
                                                        .foregroundStyle(currentDownload?.status == .paused ? .primary : Color.slooshAccent)
                                                }
                                                .frame(width: 26, height: 26)
                                            case .pending:
                                                ProgressView()
                                                    .controlSize(.small)
                                            case .completed:
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 18, weight: .semibold))
                                                    .foregroundStyle(Color.slooshAccent)
                                            case .failed:
                                                Image(systemName: "arrow.clockwise")
                                                    .font(.system(size: 18, weight: .semibold))
                                                    .foregroundStyle(.red)
                                            case nil:
                                                Image(systemName: "arrow.down.to.line")
                                                    .font(.system(size: 18, weight: .semibold))
                                                    .foregroundStyle(.primary)
                                                    .glassForeground()
                                            }
                                        }
                                        .frame(width: 50, height: 50)
                                        .background(Color.clear.glassEffect(in: Circle()))
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(currentDownload?.status == .completed ? "Удалить загрузку серии" : "Скачать серию")
                                }
                            }
                            .padding(.top, 8)
                        } else {
                            HStack(spacing: 12) {
                                Image(systemName: "calendar.badge.clock")
                                    .font(.system(size: 22, weight: .semibold))
                                    .foregroundColor(Color.slooshAccent)
                                
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Ожидается премьера")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundColor(.primary)
                                    
                                    let airDate = item.seasonEpisode?.airDate ?? item.meta?.airDate
                                    if let airDate = airDate, !airDate.isEmpty {
                                        Text("Дата выхода: \(formatAirDate(airDate))")
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundColor(.secondary)
                                    } else {
                                        Text("Дата выхода пока не объявлена")
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundColor(.secondary)
                                    }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .background(Color.clear.glassEffect(in: RoundedRectangle(cornerRadius: 16, style: .continuous)))
                            .padding(.top, 8)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 16)
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            } action: { _, newOffset in
                scrollOffset = newOffset
            }
            .navigationTitle("\(item.season) сезон, \(item.episode) серия")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundStyle(.primary)
                            .glassForeground()
                    }
                    .tint(.primary)
                    .buttonStyle(.plain)
                }
                
                if item.isAvailable {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            SlooshHaptics.selection()
                            isWatched.toggle()
                            onWatchedToggle(isWatched)
                        } label: {
                            let tint: Color = isWatched ? Color.slooshAccent : .primary
                            Image(systemName: isWatched ? "checkmark.circle.fill" : "checkmark.circle")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(tint)
                                .glassForeground(isEnabled: GlassForegroundAppearance.shouldBlend(tint: tint))
                        }
                        .tint(isWatched ? Color.slooshAccent : .primary)
                        .accessibilityLabel(isWatched ? "Отметить непросмотренной" : "Отметить просмотренной")
                    }
                }
            }
        }
        .presentationBackground { Color.clear.glassEffect(in: .rect) }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .onAppear {
            guard item.isAvailable else { return }
            let root = item.movieId.hasPrefix("kp_") || item.movieId.hasPrefix("tmdb_") ? item.movieId : "kp_\(item.movieId)"
            let progressKey = "\(root)_s\(item.season)_e\(item.episode)"
            let progressFraction = PlaybackProgressStore.shared.normalizedProgress(mediaId: progressKey)
            isWatched = PlaybackProgressStore.shared.loadWatched(mediaId: progressKey) || (progressFraction ?? 0) >= 0.9
        }
    }
    
    private func formatAirDate(_ dateStr: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: dateStr) else { return dateStr }
        
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMMM yyyy"
        return formatter.string(from: date)
    }
    
    private func handleEpisodeDownload(kpId: Int, details: MediaDetailsDto, item: DownloadItem?) {
        SlooshHaptics.action()
        
        if let item = item {
            switch item.status {
            case .downloading, .pending:
                DownloadManager.shared.pauseDownload(id: item.id)
            case .paused:
                DownloadManager.shared.resumeDownload(id: item.id)
            case .failed:
                startDownload(kpId: kpId, details: details)
            case .completed:
                DownloadManager.shared.deleteDownload(id: item.id)
            }
        } else {
            startDownload(kpId: kpId, details: details)
        }
    }
    
    private func startDownload(kpId: Int, details: MediaDetailsDto) {
        guard let vm = viewModel else { return }
        Task {
            let title = details.title ?? details.originalTitle ?? ""
            let tmdbId = details.externalIds?.tmdb ?? details.ids?.tmdb ?? Int(details.id ?? "")
            let imdbId = details.externalIds?.imdb ?? details.ids?.imdb
            await vm.fetchSources(
                kpId: kpId,
                tmdbId: tmdbId,
                imdbId: imdbId,
                title: title,
                originalTitle: details.originalTitle,
                year: details.year,
                isTv: true
            )
            
            let preferredQuality = VideoQualityPreference(rawValue: UserDefaults.standard.string(forKey: "preferredVideoQuality") ?? "Спрашивать каждый раз") ?? .ask
            let mediaKey = kpId > 0 ? "kp_\(kpId)" : (tmdbId.map { "tmdb_\($0)" } ?? "")
            let communityVoices = PlaybackAnalyticsService.shared.cachedCommunityPopularVoices(for: mediaKey)
            let savedVoiceover = PlaybackProgressStore.shared.loadLastVoiceover(kpId: kpId, source: "alloha")
            
            if let result = vm.sourceResultWrapper?.allohaResult,
               let seasonObj = result.seasons.first(where: { $0.season == item.season }),
               let epObj = seasonObj.episodes.first(where: { $0.episode == item.episode }),
               let translation = bestTranslation(in: epObj.translations, preferredName: savedVoiceover, communityPopularVoices: communityVoices) {
                DownloadManager.shared.startDownload(
                    details: details,
                    season: item.season,
                    episode: item.episode,
                    translation: translation,
                    preferredQuality: preferredQuality,
                    availableVoices: epObj.translations.map(\.name)
                )
                return
            }
            
            if let collaps = vm.sourceResultWrapper?.collapsResult,
               let seasonObj = collaps.apiResult.seasons.first(where: { $0.season == item.season }),
               let epObj = seasonObj.episodes.first(where: { $0.episode == item.episode }),
               let translation = bestTranslation(in: epObj.translations, preferredName: savedVoiceover, communityPopularVoices: communityVoices) {
                let directUrl = (translation.streamUrl?.isEmpty == false) ? translation.streamUrl : nil
                DownloadManager.shared.startDownload(
                    details: details,
                    season: item.season,
                    episode: item.episode,
                    translation: translation,
                    preferredQuality: preferredQuality,
                    directStreamUrl: directUrl,
                    customHeaders: CollapsRepository.streamHeaders,
                    availableVoices: epObj.translations.map(\.name)
                )
                return
            }
        }
    }
}

struct EpisodeCellView: View {
    let movieId: String
    let season: Int
    let episode: Int
    let fallbackTitle: String
    var seasonEpisode: TvSeasonEpisodeDto? = nil
    var details: MediaDetailsDto? = nil
    var isAvailable: Bool = true
    var isLastPlayed: Bool = false
    let onPlayTap: () -> Void
    let onUpdate: () -> Void
    let onInfoTap: (TvEpisodeDetailsDto?, TvSeasonEpisodeDto?) -> Void
    
    @State private var meta: TvEpisodeDetailsDto?
    @State private var isLoading = false
    
    @State private var progressFractionState: Double?
    @State private var isWatchedState: Bool = false
    
    @ObservedObject private var downloadManager = DownloadManager.shared
    
    private var resolvedKpId: Int {
        if let kp = details?.ids?.kp, kp > 0 { return kp }
        if let kp = details?.externalIds?.kp, kp > 0 { return kp }
        if let tmdb = details?.ids?.tmdb, tmdb > 0 { return tmdb }
        if let tmdb = details?.externalIds?.tmdb, tmdb > 0 { return tmdb }
        let clean = movieId.replacingOccurrences(of: "kp_", with: "").replacingOccurrences(of: "tmdb_", with: "")
        if let parsed = Int(clean), parsed > 0 { return parsed }
        return 0
    }
    
    init(
        movieId: String,
        season: Int,
        episode: Int,
        fallbackTitle: String = "Серия",
        seasonEpisode: TvSeasonEpisodeDto? = nil,
        details: MediaDetailsDto? = nil,
        isAvailable: Bool = true,
        isLastPlayed: Bool = false,
        onPlayTap: @escaping () -> Void = {},
        onUpdate: @escaping () -> Void = {},
        onInfoTap: @escaping (TvEpisodeDetailsDto?, TvSeasonEpisodeDto?) -> Void = { _, _ in }
    ) {
        self.movieId = movieId
        self.season = season
        self.episode = episode
        self.fallbackTitle = fallbackTitle
        self.seasonEpisode = seasonEpisode
        self.details = details
        self.isAvailable = isAvailable
        self.isLastPlayed = isLastPlayed
        self.onPlayTap = onPlayTap
        self.onUpdate = onUpdate
        self.onInfoTap = onInfoTap

        let root: String
        if let kp = details?.ids?.kp ?? details?.externalIds?.kp, kp > 0 {
            root = "kp_\(kp)"
        } else if movieId.hasPrefix("kp_") || movieId.hasPrefix("tmdb_") {
            root = movieId
        } else if let intVal = Int(movieId) {
            root = "kp_\(intVal)"
        } else {
            root = movieId
        }
        let progressKey = "\(root)_s\(season)_e\(episode)"
        let prog = PlaybackProgressStore.shared.normalizedProgress(mediaId: progressKey)
        let watched = PlaybackProgressStore.shared.loadWatched(mediaId: progressKey) || (prog ?? 0) >= 0.9
        _progressFractionState = State(initialValue: prog)
        _isWatchedState = State(initialValue: watched)
    }

    var previewUrl: URL? {
        if let still = seasonEpisode?.stillPath ?? meta?.stillPath, !still.isEmpty {
            if still.hasPrefix("http") {
                return URL(string: still)
            } else {
                return URL(string: "\(MoviesApi.activeImagesBaseURL)/api/v1/images/tmdb/w500\(still)")
            }
        }
        let backdrop = details?.previewBackdropUrl ?? details?.displayBackdropUrl ?? details?.backdrop
        if let backdrop = backdrop, !backdrop.isEmpty {
            if backdrop.hasPrefix("http") {
                return URL(string: backdrop)
            } else {
                return URL(string: "\(MoviesApi.activeImagesBaseURL)/api/v1/images/tmdb/w500\(backdrop)")
            }
        }
        return nil
    }
    
    private var progressKey: String {
        let root: String
        let effectiveDetails = details
        if let kp = effectiveDetails?.ids?.kp ?? effectiveDetails?.externalIds?.kp, kp > 0 {
            root = "kp_\(kp)"
        } else if movieId.hasPrefix("kp_") || movieId.hasPrefix("tmdb_") {
            root = movieId
        } else if let intVal = Int(movieId) {
            root = "kp_\(intVal)"
        } else {
            root = movieId
        }
        return "\(root)_s\(season)_e\(episode)"
    }
    
    private func updateProgressState() {
        guard isAvailable else { return }
        progressFractionState = PlaybackProgressStore.shared.normalizedProgress(mediaId: progressKey)
        isWatchedState = PlaybackProgressStore.shared.loadWatched(mediaId: progressKey) || (progressFractionState ?? 0) >= 0.9
    }
    
    private func formatEpisodeAirDate(_ dateStr: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: dateStr) else { return dateStr }
        
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMMM yyyy"
        return formatter.string(from: date)
    }

    private func formatShortAirDate(_ dateStr: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: dateStr) else { return dateStr }
        
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMM"
        return formatter.string(from: date)
    }

    private var previewShade: some View {
        LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .top, endPoint: .bottom)
            .frame(height: 24)
            .allowsHitTesting(false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                // Preview Image
                AsyncCachedImage(
                    url: previewUrl,
                    maxPixelSize: 640,
                    revealStyle: .vignetteMaterialize(cornerRadius: 12)
                ) {
                    PosterShimmerPlaceholder(cornerRadius: 12, seed: previewUrl?.absoluteString)
                        .frame(width: 160, height: 90)
                } content: { image in
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 160, height: 90)
                        .opacity(isAvailable ? 1.0 : 0.85)
                        .background(Color(UIColor.tertiarySystemFill))
                        .overlay(alignment: .bottom) { previewShade }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                } fallback: {
                    ZStack {
                        LinearGradient(
                            colors: [Color(white: 0.16), Color(white: 0.10)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        Image(systemName: isAvailable ? "play.circle.fill" : "calendar.badge.clock")
                            .font(.system(size: 24))
                            .foregroundColor(.white.opacity(0.35))
                    }
                    .frame(width: 160, height: 90)
                    .overlay(alignment: .bottom) { previewShade }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .animation(.easeInOut(duration: 0.25), value: previewUrl)
                
                // Progress Bar (Bottom Aligned, only if available)
                if isAvailable, let progress = progressFractionState, progress > 0.02 {
                    VStack {
                        Spacer()
                        ZStack(alignment: .leading) {
                            Rectangle()
                                .fill(.white.opacity(0.2))
                                .frame(height: 3)
                            
                            Rectangle()
                                .fill(isWatchedState ? Color.gray : Color.slooshAccent)
                                .frame(width: 160 * CGFloat(progress), height: 3)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                
                // Rating overlay on top-left of the card (Unified with design system, only if available)
                if isAvailable {
                    let ratingVal: Double? = {
                        if let v = seasonEpisode?.voteAverage, v > 0 { return v }
                        if let v = meta?.ratings?.tmdb ?? meta?.ratings?.imdb, v > 0 { return v }
                        return nil
                    }()
                    if let rating = ratingVal {
                        VStack {
                            HStack {
                                MediaCardBadge(style: .rating(rating), size: .compact)
                                    .padding(6)
                                Spacer()
                            }
                            Spacer()
                        }
                    } else if episode == 0 {
                        VStack {
                            HStack {
                                MediaCardBadge(style: .tag("Пилот"), size: .compact)
                                    .padding(6)
                                Spacer()
                            }
                            Spacer()
                        }
                    }
                } else {
                    // Unreleased badge on top-left of the card
                    VStack {
                        HStack {
                            let rawDate = seasonEpisode?.airDate ?? meta?.airDate
                            MediaCardBadge(
                                style: .upcoming(rawDate.map { formatShortAirDate($0) } ?? "Скоро", systemImage: "calendar"),
                                size: .compact
                            )
                            .padding(6)
                            Spacer()
                        }
                        Spacer()
                    }
                }
                
                // Watched Checkmark Badge (Top-Right, only if available)
                if isAvailable && isWatchedState {
                    VStack {
                        HStack {
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 18))
                                .foregroundColor(Color.slooshAccent)
                                .shadow(color: .black.opacity(0.8), radius: 3, x: 0, y: 1)
                                .padding([.top, .trailing], 8)
                        }
                        Spacer()
                    }
                }
                
                // Download Badge (Top-Right, shifted left if watched is present, only if available)
                if isAvailable && resolvedKpId > 0 {
                    let downloadItem = downloadManager.getDownloadItem(kpId: resolvedKpId, season: season, episode: episode)
                    if let dlItem = downloadItem {
                        VStack {
                            HStack {
                                Spacer()
                                if dlItem.status == .completed {
                                    Image(systemName: "arrow.down.circle.fill")
                                        .font(.system(size: 16))
                                        .foregroundColor(Color.slooshAccent)
                                        .shadow(color: .black.opacity(0.8), radius: 3, x: 0, y: 1)
                                        .padding([.top, .trailing], 8)
                                        .padding(.trailing, isWatchedState ? 20 : 0) // Shift left if checkmark is there
                                } else if dlItem.status == .downloading {
                                    ZStack {
                                        Circle()
                                            .stroke(Color.black.opacity(0.4), lineWidth: 1.5)
                                            .frame(width: 14, height: 14)
                                        Circle()
                                            .trim(from: 0.0, to: dlItem.progress)
                                            .stroke(Color.slooshAccent, lineWidth: 1.5)
                                            .frame(width: 14, height: 14)
                                            .rotationEffect(Angle(degrees: -90))
                                    }
                                    .shadow(color: .black.opacity(0.8), radius: 3, x: 0, y: 1)
                                    .padding([.top, .trailing], 8)
                                    .padding(.trailing, isWatchedState ? 20 : 0)
                                }
                            }
                            Spacer()
                        }
                    }
                }

                // Last Played Border (Centered, matches size, no clipping, only if available)
                if isAvailable && isLastPlayed {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.slooshAccent, lineWidth: 2)
                }
            }
            .frame(width: 160, height: 90)
            .contentShape(RoundedRectangle(cornerRadius: 12))
            .contextMenu {
                if isAvailable {
                    Button {
                        onPlayTap()
                    } label: {
                        Label("Смотреть", systemImage: "play.fill")
                    }
                }
                
                Button {
                    onInfoTap(meta, seasonEpisode)
                } label: {
                    Label("О серии", systemImage: "info.circle")
                }
                
                if isAvailable {
                    if resolvedKpId > 0, let dlItem = downloadManager.getDownloadItem(kpId: resolvedKpId, season: season, episode: episode), dlItem.status == .completed {
                        Button(role: .destructive) {
                            downloadManager.deleteDownload(id: dlItem.id)
                        } label: {
                            Label("Удалить загрузку", systemImage: "trash")
                        }
                    }

                    Divider()
                    
                    if isWatchedState {
                        Button(role: .destructive) {
                            PlaybackProgressStore.shared.setWatched(mediaId: progressKey, watched: false)
                            updateProgressState()
                            onUpdate()
                        } label: {
                            Label("Сбросить прогресс", systemImage: "arrow.counterclockwise")
                        }
                    } else {
                        Button {
                            PlaybackProgressStore.shared.markAsWatched(mediaId: progressKey)
                            updateProgressState()
                            onUpdate()
                        } label: {
                            Label("Отметить как просмотренную", systemImage: "checkmark.circle")
                        }
                    }
                }
            }
            
            let rawTitle = seasonEpisode?.name ?? meta?.name ?? (episode == 0 ? "Пилотная серия" : fallbackTitle)
            let displayTitle: String = {
                if episode == 0 {
                    return rawTitle
                }
                return rawTitle.hasPrefix("\(episode).") ? rawTitle : "\(episode). \(rawTitle)"
            }()
            
            HStack(alignment: .top, spacing: 4) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(displayTitle)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    
                    let airDate = seasonEpisode?.airDate ?? meta?.airDate ?? (episode == 0 ? (details?.releaseDate) : nil)
                    if let airDate = airDate, !airDate.isEmpty {
                        Text(formatEpisodeAirDate(airDate))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                
                Button {
                    onInfoTap(meta, seasonEpisode)
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 15))
                        .backdropForeground(opacity: 0.65)
                        .padding(.leading, 4)
                }
                .buttonStyle(.plain)
            }
            .frame(width: 160)
        }
        .animation(.easeInOut(duration: 0.25), value: isLoading)
        .task(id: "\(season)-\(episode)") {
            updateProgressState()
            if seasonEpisode != nil { return }
            if isLoading { return }
            // Brief pause so season-level getSeason can finish, avoiding redundant individual network calls
            try? await Task.sleep(nanoseconds: 200_000_000)
            if Task.isCancelled || seasonEpisode != nil || isLoading { return }
            isLoading = true
            meta = nil
            do {
                if !movieId.isEmpty {
                    meta = try await MoviesRepository.shared.getEpisodeDetails(id: movieId, season: season, episode: episode)
                }
            } catch {
                // Ignore
            }
            isLoading = false
        }
    }
}

struct InlineEpisodesSection: View {
    @ObservedObject var viewModel: DetailsViewModel
    let details: MediaDetailsDto
    var horizontalPadding: CGFloat = 16
    let onEpisodeTap: (Int, Int) -> Void

    @State private var selectedSeason: Int = 1
    @State private var selectedEpisodeForSheet: EpisodeDetailsSheetItem? = nil
    @State private var fullyWatchedSeasons: Set<Int> = []
    @State private var redrawTrigger: Bool = false
    @State private var currentSeasonData: TvSeasonDto? = nil

    var allSeasons: [Int] {
        let streamSeasons = viewModel.inlineSourceWrapper?.allohaResult?.seasons.map { $0.season } ?? []
        let metaSeasons = details.seasons?.compactMap { $0.seasonNumber }.filter { $0 > 0 } ?? []
        let combined = Array(Set(streamSeasons + metaSeasons)).sorted()
        return combined.isEmpty ? streamSeasons : combined
    }

    var rawId: String {
        details.ids?.kp?.description ?? details.id?.replacingOccurrences(of: "kp_", with: "") ?? ""
    }

    var tvSeriesId: String {
        if let tmdb = details.externalIds?.tmdb ?? details.ids?.tmdb, tmdb > 0 {
            return String(tmdb)
        }
        if let kp = details.ids?.kp ?? details.externalIds?.kp, kp > 0 {
            return "kp_\(kp)"
        }
        return details.id ?? rawId
    }

    var episodesForSelectedSeason: [Int] {
        let streamEpisodes = viewModel.inlineSourceWrapper?.allohaResult?.seasons.first(where: { $0.season == selectedSeason })?.episodes.map { $0.episode } ?? []
        let metaEpisodes = currentSeasonData?.episodes?.compactMap { $0.episodeNumber } ?? []
        let combined = Array(Set(streamEpisodes + metaEpisodes)).sorted()
        return combined.isEmpty ? streamEpisodes : combined
    }

    private func isEpisodeAvailable(_ episode: Int) -> Bool {
        guard let seasonObj = viewModel.inlineSourceWrapper?.allohaResult?.seasons.first(where: { $0.season == selectedSeason }) else {
            return false
        }
        return seasonObj.episodes.contains(where: { $0.episode == episode })
    }

    private func episodesCount(for seasonNum: Int) -> Int {
        let streamCount = viewModel.inlineSourceWrapper?.allohaResult?.seasons.first(where: { $0.season == seasonNum })?.episodes.count ?? 0
        if streamCount > 0 { return streamCount }
        return details.seasons?.first(where: { $0.seasonNumber == seasonNum })?.episodeCount ?? 0
    }

    private func loadCurrentSeason() {
        let idToFetch = tvSeriesId
        Task {
            do {
                currentSeasonData = try await MoviesRepository.shared.getSeason(id: idToFetch, season: selectedSeason)
            } catch {
                currentSeasonData = nil
            }
        }
    }

    private func updateWatchedSeasons() {
        guard let seasons = viewModel.inlineSourceWrapper?.allohaResult?.seasons else { return }
        var completed = Set<Int>()

        for s in seasons {
            let episodes = s.episodes.map { $0.episode }
            if !episodes.isEmpty {
                let allWatched = episodes.allSatisfy { ep in
                    let progressKey = "kp_\(rawId)_s\(s.season)_e\(ep)"
                    let progressFraction = PlaybackProgressStore.shared.normalizedProgress(mediaId: progressKey)
                    return PlaybackProgressStore.shared.loadWatched(mediaId: progressKey) || (progressFraction ?? 0) >= 0.9
                }
                if allWatched {
                    completed.insert(s.season)
                }
            }
        }
        self.fullyWatchedSeasons = completed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Сезоны и серии")
                .detailHeading()
                .backdropForeground()
                .padding(.horizontal, horizontalPadding)

            if viewModel.isFetchingInlineSeasons && allSeasons.isEmpty {
                loadingView
            } else if allSeasons.isEmpty {
                Text("Эпизоды не найдены")
                    .font(.system(size: 15))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, horizontalPadding)
            } else {
                seasonPickerView
                episodesListView
            }
        }
        .onAppear {
            updateWatchedSeasons()
            guard let kpId = details.ids?.kp else {
                loadCurrentSeason()
                return
            }
            let lastSeason = PlaybackProgressStore.shared.loadLastSeason(kpId: kpId)
            if let lastSeason, allSeasons.contains(lastSeason) {
                selectedSeason = lastSeason
            } else if let firstSeason = allSeasons.first {
                selectedSeason = firstSeason
            }
            loadCurrentSeason()
        }
        .onChange(of: selectedSeason) { _, _ in
            loadCurrentSeason()
        }
        .onChange(of: allSeasons) { _, newSeasons in
            updateWatchedSeasons()
            if !newSeasons.contains(selectedSeason), let first = newSeasons.first {
                selectedSeason = first
            }
            loadCurrentSeason()
        }
        .sheet(item: $selectedEpisodeForSheet) { item in
            EpisodeDetailsSheet(
                item: item,
                details: details,
                viewModel: viewModel,
                onPlay: { () -> Void in
                    onEpisodeTap(item.season, item.episode)
                },
                onWatchedToggle: { (isWatched: Bool) -> Void in
                    let progressKey = "kp_\(item.movieId)_s\(item.season)_e\(item.episode)"
                    if isWatched {
                        PlaybackProgressStore.shared.markAsWatched(mediaId: progressKey)
                    } else {
                        PlaybackProgressStore.shared.setWatched(mediaId: progressKey, watched: false)
                    }
                    updateWatchedSeasons()
                    redrawTrigger.toggle()
                }
            )
            .environmentObject(viewModel)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .environment(\.colorScheme, .dark)
            .preferredColorScheme(.dark)
        }
    }

    @ViewBuilder
    private var loadingView: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(0..<4, id: \.self) { index in
                    PosterShimmerPlaceholder(cornerRadius: 12, seed: "episode_skeleton_\(index)")
                        .frame(width: 160, height: 90)
                }
            }
            .padding(.horizontal, horizontalPadding)
        }
    }

    @ViewBuilder
    private var seasonPickerView: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 8) {
                ForEach(allSeasons, id: \.self) { season in
                    Button(action: {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                            selectedSeason = season
                        }
                    }) {
                        HStack(spacing: 6) {
                            Text("\(season) сезон")
                                .font(.system(size: 14, weight: .semibold))
                            if fullyWatchedSeasons.contains(season) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(selectedSeason == season ? .black : Color.slooshAccent)
                                    .font(.system(size: 12, weight: .bold))
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            ZStack {
                                if selectedSeason == season {
                                    Capsule().fill(Color.white)
                                } else {
                                    Color.clear.glassEffect(in: Capsule())
                                }
                            }
                        )
                        .foregroundColor(selectedSeason == season ? .black : .primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, horizontalPadding)
        }
    }

    @ViewBuilder
    private var episodesListView: some View {
        let effectiveKp = details.ids?.kp ?? details.externalIds?.kp ?? (rawId.hasPrefix("kp_") ? Int(rawId.dropFirst(3)) : nil)
        let rootKey = effectiveKp.map { "kp_\($0)" } ?? (rawId.hasPrefix("tmdb_") ? rawId : "tmdb_\(rawId)")
        let lastPlayedSeason = PlaybackProgressStore.shared.loadLastSeason(mediaKey: rootKey) ?? (effectiveKp.flatMap { PlaybackProgressStore.shared.loadLastSeason(kpId: $0) })
        let lastPlayedEpisode = PlaybackProgressStore.shared.loadLastEpisode(mediaKey: rootKey) ?? (effectiveKp.flatMap { PlaybackProgressStore.shared.loadLastEpisode(kpId: $0) })

        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(episodesForSelectedSeason, id: \.self) { episode in
                        let isAvailable = isEpisodeAvailable(episode)
                        let isLastPlayed = (selectedSeason == lastPlayedSeason && episode == lastPlayedEpisode)
                        let seasonEpisode: TvSeasonEpisodeDto? = {
                            if let found = currentSeasonData?.episodes?.first(where: { $0.episodeNumber == episode }) {
                                return found
                            }
                            if episode == 0 {
                                return TvSeasonEpisodeDto(
                                    id: 0,
                                    name: "Пилотная серия",
                                    overview: viewModel.details?.description ?? "Пилотный выпуск сериала.",
                                    airDate: currentSeasonData?.airDate ?? viewModel.details?.releaseDate ?? "",
                                    episodeNumber: 0,
                                    seasonNumber: selectedSeason,
                                    stillPath: viewModel.details?.previewBackdropUrl ?? viewModel.details?.displayBackdropUrl ?? viewModel.details?.backdrop,
                                    voteAverage: 0,
                                    duration: currentSeasonData?.episodes?.first?.duration
                                )
                            }
                            return nil
                        }()
                        Button(action: {
                            if isAvailable {
                                SlooshHaptics.action()
                                onEpisodeTap(selectedSeason, episode)
                            } else {
                                selectedEpisodeForSheet = EpisodeDetailsSheetItem(
                                    movieId: rawId,
                                    season: selectedSeason,
                                    episode: episode,
                                    meta: nil,
                                    seasonEpisode: seasonEpisode,
                                    fallbackTitle: "Серия",
                                    isAvailable: false
                                )
                            }
                        }) {
                            EpisodeCellView(
                                movieId: rawId,
                                season: selectedSeason,
                                episode: episode,
                                fallbackTitle: "Серия",
                                seasonEpisode: seasonEpisode,
                                details: details,
                                isAvailable: isAvailable,
                                isLastPlayed: isLastPlayed,
                                onPlayTap: { () -> Void in
                                    if isAvailable {
                                        onEpisodeTap(selectedSeason, episode)
                                    }
                                },
                                onUpdate: { () -> Void in
                                    updateWatchedSeasons()
                                    redrawTrigger.toggle()
                                },
                                onInfoTap: { (fetchedMeta: TvEpisodeDetailsDto?, epData: TvSeasonEpisodeDto?) -> Void in
                                    selectedEpisodeForSheet = EpisodeDetailsSheetItem(
                                        movieId: rawId,
                                        season: selectedSeason,
                                        episode: episode,
                                        meta: fetchedMeta,
                                        seasonEpisode: epData ?? seasonEpisode,
                                        fallbackTitle: "Серия",
                                        isAvailable: isAvailable
                                    )
                                }
                            )
                            .environmentObject(viewModel)
                            .id("\(selectedSeason)-\(episode)-\(seasonEpisode?.id ?? 0)-\(isAvailable)-\(redrawTrigger)")
                        }
                        .buttonStyle(.plain)
                        .id("\(selectedSeason)-\(episode)")
                    }
                }
                .padding(.horizontal, horizontalPadding)
            }
            .onAppear {
                scrollToLastPlayed(proxy: proxy)
            }
            .onChange(of: selectedSeason) { _, _ in
                scrollToLastPlayed(proxy: proxy)
            }
            .onChange(of: episodesForSelectedSeason) { _, _ in
                scrollToLastPlayed(proxy: proxy)
            }
        }
    }

    private func scrollToLastPlayed(proxy: ScrollViewProxy) {
        guard let kpId = details.ids?.kp else { return }
        let lastSeason = PlaybackProgressStore.shared.loadLastSeason(kpId: kpId) ?? 1
        let lastEpisode = PlaybackProgressStore.shared.loadLastEpisode(kpId: kpId) ?? 1

        if selectedSeason == lastSeason {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                withAnimation(.spring(response: 0.45, dampingFraction: 0.82)) {
                    proxy.scrollTo("\(lastSeason)-\(lastEpisode)", anchor: .center)
                }
            }
        }
    }
}

// Обертка для Identifiable, чтобы использовать в .sheet(item:)
struct SourceResultWrapper: Identifiable {
    let id = UUID()
    var allohaResult: AllohaApiResult?
    var collapsResult: CollapsParser.ParseResult?
    var kpId: Int?
}

@MainActor
class DetailsViewModel: ObservableObject {
    @Published var details: MediaDetailsDto?
    @Published var isLoading = true

    @Published var isFetchingSources = false
    @Published var hasFinishedSourceFetch = false
    @Published var sourceResultWrapper: SourceResultWrapper?

    @Published var inlineSourceWrapper: SourceResultWrapper?
    @Published var selectedInlineSeason: Int = 1
    @Published var isFetchingInlineSeasons = false

    @Published var relatedStudio: RelatedStudioResponse? = nil
    @Published var movieCollection: MovieCollectionDto? = nil
    @Published var isFetchingRelatedStudio = false
    @Published var isFetchingCollection = false

    @Published var isFavorite: Bool = false

    private let allohaTranslationPreferenceKey = "alloha_last_translation_name"
    private var favoritesCancellable: AnyCancellable?
    private var detailsRefreshCancellable: AnyCancellable?
    private var trackedDetailsKey: String?
    private var detailLoadGeneration = 0
    private var secondaryGeneration = 0
    private var inlineSeasonsTask: Task<Void, Never>?
    private var relatedStudioTask: Task<Void, Never>?
    private var movieCollectionTask: Task<Void, Never>?
    private var sourceFetchGeneration = 0

    init(id: String? = nil, type: String? = nil) {
        if let id = id {
            self.trackedDetailsKey = MoviesRepository.shared.canonicalDetailsKey(id: id, type: type)
            if let cached = MoviesRepository.shared.getCachedDetails(id: id, type: type) {
                self.details = cached
                self.isLoading = false
                self.checkFavoriteStatus()
            }
        }
        favoritesCancellable = FavoritesRepository.shared.$favorites
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.checkFavoriteStatus()
            }
        detailsRefreshCancellable = MoviesRepository.shared.detailsDidRefresh
            .receive(on: DispatchQueue.main)
            .sink { [weak self] update in
                guard let self, let key = self.trackedDetailsKey, update.cacheKey == key else { return }
                self.details = update.details
                PlaybackProgressStore.shared.saveMetadata(details: update.details)
                self.checkFavoriteStatus()
            }
    }

    func cancelPendingDetailWork() {
        detailLoadGeneration &+= 1
        cancelSecondaryTasks()
        isLoading = false
    }

    private func isCurrentDetailRequest(key: String, generation: Int) -> Bool {
        !Task.isCancelled && trackedDetailsKey == key && detailLoadGeneration == generation
    }

    private func isCurrentSecondaryRequest(key: String?, generation: Int) -> Bool {
        !Task.isCancelled && trackedDetailsKey == key && secondaryGeneration == generation
    }

    func cancelSecondaryTasks() {
        secondaryGeneration &+= 1
        inlineSeasonsTask?.cancel()
        inlineSeasonsTask = nil
        relatedStudioTask?.cancel()
        relatedStudioTask = nil
        movieCollectionTask?.cancel()
        movieCollectionTask = nil
        isFetchingInlineSeasons = false
        isFetchingRelatedStudio = false
        isFetchingCollection = false
    }

    // MARK: - Sources cache (5 min TTL)
    private var sourcesCache: [String: (wrapper: SourceResultWrapper, expiresAt: Date)] = [:]
    private let sourcesCacheTtl: TimeInterval = 5 * 60

    func prepareSourceSheet(kpId: Int, tmdbId: Int? = nil, isTv: Bool? = nil) {
        sourceFetchGeneration += 1
        let isTvResolved: Bool = {
            if let isTv = isTv { return isTv }
            if let type = details?.type?.lowercased() {
                if type == "tv" || type == "serial" || type == "series" { return true }
                if type == "movie" { return false }
            }
            if let seasons = details?.seasons, !seasons.isEmpty { return true }
            return false
        }()

        let effectiveTmdbId = tmdbId ?? details?.externalIds?.tmdb ?? details?.ids?.tmdb ?? Int(details?.id ?? "")
        let baseKey = kpId > 0 ? "kp_\(kpId)" : (effectiveTmdbId.map { "tmdb_\($0)" } ?? "")
        let typeSuffix = isTvResolved ? "_tv" : "_movie"
        let cacheKey = baseKey.isEmpty ? "" : (baseKey + typeSuffix)
        PlaybackAnalyticsService.shared.preloadVoiceoverStats(mediaKey: baseKey)

        if !cacheKey.isEmpty, let cached = sourcesCache[cacheKey], cached.expiresAt > Date() {
            sourceResultWrapper = cached.wrapper
            isFetchingSources = false
            hasFinishedSourceFetch = true
        } else {
            sourceResultWrapper = nil
            isFetchingSources = true
            hasFinishedSourceFetch = false
        }
    }

    func resetSourceSheet() {
        sourceFetchGeneration += 1
        sourceResultWrapper = nil
        isFetchingSources = false
        hasFinishedSourceFetch = false
    }

    func saveAllohaTranslation(_ name: String?) {
        guard let name = name, !name.isEmpty else { return }
        guard !isOriginalOrEnglishTranslation(name) else { return }
        UserDefaults.standard.set(name, forKey: allohaTranslationPreferenceKey)
    }

    func loadDetails(id: String, type: String? = nil, force: Bool = false, studio: StudioBrand? = nil) async {
        guard !Task.isCancelled else { return }
        let inferredType = type ?? (id.hasPrefix("tv_") ? "tv" : (id.hasPrefix("movie_") ? "movie" : nil))
        let requestKey = MoviesRepository.shared.canonicalDetailsKey(id: id, type: inferredType)
        let changedTitle = trackedDetailsKey != nil && trackedDetailsKey != requestKey
        if changedTitle {
            cancelSecondaryTasks()
            details = nil
            relatedStudio = nil
            movieCollection = nil
            inlineSourceWrapper = nil
            selectedInlineSeason = 1
            isFavorite = false
        }
        trackedDetailsKey = requestKey
        detailLoadGeneration &+= 1
        let generation = detailLoadGeneration
        guard isCurrentDetailRequest(key: requestKey, generation: generation) else { return }
        let hasMatchingDetails = details.map { current in
            if CatalogKPIdentityPolicy.number(id) != nil {
                return CatalogKPIdentityPolicy.acceptsDetails(requestID: id, detailID: current.id,
                                                               externalKP: current.externalIds?.kp, idsKP: current.ids?.kp)
            }
            return (current.id == id || current.ids?.kp?.description == id)
                && (inferredType == nil || current.type == inferredType)
        } ?? false

        if CatalogKPIdentityPolicy.number(id) != nil && !hasMatchingDetails && details != nil {
            // Do not display or keep secondary sections from a different cached title
            // while resolving the explicit KP route.
            cancelSecondaryTasks()
            details = nil
            relatedStudio = nil
            movieCollection = nil
            inlineSourceWrapper = nil
        }

        if !force && hasMatchingDetails {
            isLoading = false
            checkFavoriteStatus()
            loadSecondarySectionsIfNeeded(id: id, inferredType: inferredType, studio: studio, force: false)
            if !MoviesRepository.shared.isDetailsFresh(id: id, type: inferredType) {
                _ = try? await MoviesRepository.shared.getDetails(id: id, type: inferredType, force: false)
            }
            return
        }

        if details == nil {
            isLoading = true
        }

        do {
            let loaded = try await MoviesRepository.shared.getDetails(id: id, type: inferredType, force: force)
            guard isCurrentDetailRequest(key: requestKey, generation: generation) else { return }
            if let loaded {
                details = loaded
                PlaybackProgressStore.shared.saveMetadata(details: loaded)
            }
            checkFavoriteStatus()
            isLoading = false
            loadSecondarySectionsIfNeeded(id: id, inferredType: inferredType, studio: studio, force: force)
        } catch {
            guard isCurrentDetailRequest(key: requestKey, generation: generation) else { return }
            print("Error loading details: \(error)")
            isLoading = false
        }
    }

    private func loadSecondarySectionsIfNeeded(id: String, inferredType: String?, studio: StudioBrand?, force: Bool) {
        guard !Task.isCancelled, let currentDetails = details else { return }
        let requestKey = trackedDetailsKey
        let generation = secondaryGeneration
        let explicitKP = CatalogKPIdentityPolicy.number(id)
        let isTv = explicitKP != nil
            ? (currentDetails.type ?? inferredType) == "tv"
            : currentDetails.type == "tv" || inferredType == "tv"
        let effectiveKpId = currentDetails.ids?.kp ?? currentDetails.externalIds?.kp ?? (id.hasPrefix("kp_") ? Int(id.replacingOccurrences(of: "kp_", with: "")) : nil)
        let tmdbId = currentDetails.externalIds?.tmdb ?? currentDetails.ids?.tmdb ?? Int(currentDetails.id ?? "")
        let effectiveImdbId = currentDetails.externalIds?.imdb ?? currentDetails.ids?.imdb

        if isTv,
           (force || inlineSourceWrapper == nil),
           !isFetchingInlineSeasons,
           ((effectiveKpId ?? 0) > 0 || (tmdbId ?? 0) > 0 || effectiveImdbId != nil || !(currentDetails.title ?? "").isEmpty) {
            inlineSeasonsTask?.cancel()
            inlineSeasonsTask = Task { [weak self] in
                await self?.fetchInlineSeasons(
                    kpId: effectiveKpId ?? 0,
                    tmdbId: tmdbId,
                    imdbId: effectiveImdbId,
                    title: currentDetails.title,
                    originalTitle: currentDetails.originalTitle,
                    year: currentDetails.year,
                    requestKey: requestKey,
                    generation: generation
                )
            }
        }

        let catalogID = CatalogKPIdentityPolicy.secondaryRequestID(
            requestID: id, detailID: currentDetails.id, detailType: currentDetails.type,
            externalKP: currentDetails.externalIds?.kp, idsKP: currentDetails.ids?.kp,
            externalTMDB: currentDetails.externalIds?.tmdb, idsTMDB: currentDetails.ids?.tmdb
        )
        let studioToFetch = currentDetails.identifiedStudio ?? studio
        let resolvedType = currentDetails.type ?? inferredType ?? "movie"
        if force || relatedStudio == nil {
            relatedStudioTask?.cancel()
            relatedStudioTask = Task { [weak self] in
                await self?.fetchRelatedByStudio(type: resolvedType, id: catalogID, requestedID: id, studio: studioToFetch,
                                                 requestKey: requestKey, generation: generation)
            }
        }
        if !isTv && (force || movieCollection == nil) {
            movieCollectionTask?.cancel()
            movieCollectionTask = Task { [weak self] in
                await self?.fetchMovieCollection(id: catalogID, requestKey: requestKey, generation: generation)
            }
        }
    }

    private func fetchRelatedByStudio(type: String, id: String, requestedID: String? = nil, studio: StudioBrand? = nil,
                                      requestKey: String?, generation: Int) async {
        guard isCurrentSecondaryRequest(key: requestKey, generation: generation) else { return }
        isFetchingRelatedStudio = true
        defer {
            if isCurrentSecondaryRequest(key: requestKey, generation: generation) { isFetchingRelatedStudio = false }
        }
        
        func isOtherRelease(_ item: MediaDto) -> Bool {
            !CatalogKPIdentityPolicy.isSameRelease(
                requestID: requestedID ?? id, catalogID: id, type: type,
                itemID: item.id, itemType: item.type, itemKP: item.externalIds?.kp, itemTMDB: item.externalIds?.tmdb
            )
        }

        let result = await MoviesRepository.shared.getRelatedByStudio(type: type, id: id)
        guard isCurrentSecondaryRequest(key: requestKey, generation: generation) else { return }
        if let apiResult = result {
            let items = apiResult.allItems
            if !items.isEmpty {
                let otherMovies = items.filter(isOtherRelease)
                if !otherMovies.isEmpty {
                    let randomized = Array(otherMovies.shuffled().prefix(20))
                    self.relatedStudio = RelatedStudioResponse(
                        items: randomized,
                        label: apiResult.label,
                        tmdbId: apiResult.tmdbId,
                        type: apiResult.type,
                        logo: apiResult.logo,
                        page: apiResult.page,
                        totalPages: apiResult.totalPages,
                        totalResults: randomized.count
                    )
                    return
                }
            }
        }
        
        if let brand = studio {
            do {
                let collection = try await MoviesRepository.shared.getCollection(id: brand.id, page: 1)
                guard isCurrentSecondaryRequest(key: requestKey, generation: generation) else { return }
                let otherMovies = collection.items.filter(isOtherRelease)
                if !otherMovies.isEmpty {
                    let randomized = Array(otherMovies.shuffled().prefix(20))
                    self.relatedStudio = RelatedStudioResponse(
                        items: randomized,
                        label: brand.name,
                        tmdbId: brand.tmdbId,
                        type: brand.isNetwork ? "tv" : "movie",
                        logo: brand.logo,
                        page: 1,
                        totalPages: collection.totalPages,
                        totalResults: randomized.count
                    )
                }
            } catch {
                // Ignore fallback error
            }
        }
    }

    private func fetchMovieCollection(id: String, requestKey: String?, generation: Int) async {
        guard isCurrentSecondaryRequest(key: requestKey, generation: generation) else { return }
        isFetchingCollection = true
        defer {
            if isCurrentSecondaryRequest(key: requestKey, generation: generation) { isFetchingCollection = false }
        }
        let result = await MoviesRepository.shared.getMovieCollection(id: id)
        guard isCurrentSecondaryRequest(key: requestKey, generation: generation) else { return }
        self.movieCollection = result
    }

    private func fetchInlineSeasons(
        kpId: Int,
        tmdbId: Int? = nil,
        imdbId: String? = nil,
        title: String? = nil,
        originalTitle: String? = nil,
        year: Int? = nil,
        requestKey: String?,
        generation: Int
    ) async {
        guard isCurrentSecondaryRequest(key: requestKey, generation: generation) else { return }
        isFetchingInlineSeasons = true
        defer {
            if isCurrentSecondaryRequest(key: requestKey, generation: generation) { isFetchingInlineSeasons = false }
        }

        let effectiveTmdbId = tmdbId ?? details?.externalIds?.tmdb ?? details?.ids?.tmdb ?? Int(details?.id ?? "")
        let effectiveImdbId = imdbId ?? details?.externalIds?.imdb ?? details?.ids?.imdb
        let effectiveTitle = (title?.isEmpty == false ? title : details?.title) ?? ""
        let effectiveOriginal = originalTitle ?? details?.originalTitle
        let effectiveYear = year ?? details?.year
        let effectiveKp = kpId > 0 ? kpId : (self.details?.ids?.kp ?? self.details?.externalIds?.kp)
        let preferredRaw = UserDefaults.standard.string(forKey: "preferredStreamSource") ?? MediaStreamSource.source1.rawValue
        let preferCollaps = (MediaStreamSource(rawValue: preferredRaw) == .source2)
        let resolvedKpId = kpId > 0 ? kpId : (effectiveTmdbId ?? 0)

        if preferCollaps {
            if let collaps = try? await CollapsRepository.shared.fetchMedia(
                kpId: effectiveKp,
                imdbId: effectiveImdbId,
                title: effectiveTitle,
                isTv: true
            ), collaps.apiResult.isSerial && !collaps.apiResult.seasons.isEmpty {
                guard isCurrentSecondaryRequest(key: requestKey, generation: generation) else { return }
                self.inlineSourceWrapper = SourceResultWrapper(allohaResult: collaps.apiResult, collapsResult: collaps, kpId: resolvedKpId)
                return
            }
            guard isCurrentSecondaryRequest(key: requestKey, generation: generation) else { return }
            if let al = try? await AllohaRepository.shared.fetchByKpId(
                kpId: kpId,
                tmdbId: effectiveTmdbId,
                imdbId: effectiveImdbId,
                title: effectiveTitle,
                originalTitle: effectiveOriginal,
                year: effectiveYear,
                isTv: true
            ), al.isSerial && !al.seasons.isEmpty {
                guard isCurrentSecondaryRequest(key: requestKey, generation: generation) else { return }
                self.inlineSourceWrapper = SourceResultWrapper(allohaResult: al, collapsResult: nil, kpId: resolvedKpId)
            }
        } else {
            if let al = try? await AllohaRepository.shared.fetchByKpId(
                kpId: kpId,
                tmdbId: effectiveTmdbId,
                imdbId: effectiveImdbId,
                title: effectiveTitle,
                originalTitle: effectiveOriginal,
                year: effectiveYear,
                isTv: true
            ), al.isSerial && !al.seasons.isEmpty {
                guard isCurrentSecondaryRequest(key: requestKey, generation: generation) else { return }
                self.inlineSourceWrapper = SourceResultWrapper(allohaResult: al, collapsResult: nil, kpId: resolvedKpId)
                return
            }
            guard isCurrentSecondaryRequest(key: requestKey, generation: generation) else { return }
            if let collaps = try? await CollapsRepository.shared.fetchMedia(
                kpId: effectiveKp,
                imdbId: effectiveImdbId,
                title: effectiveTitle,
                isTv: true
            ), collaps.apiResult.isSerial && !collaps.apiResult.seasons.isEmpty {
                guard isCurrentSecondaryRequest(key: requestKey, generation: generation) else { return }
                self.inlineSourceWrapper = SourceResultWrapper(allohaResult: collaps.apiResult, collapsResult: collaps, kpId: resolvedKpId)
            }
        }
    }

    func checkFavoriteStatus() {
        guard let details = details else { return }
        guard let (mediaId, mediaType) = favoriteKey(for: details) else { return }
        var fav = FavoritesRepository.shared.isFavorite(mediaId: mediaId, mediaType: mediaType)
        if !fav, let kpId = details.ids?.kp?.description {
            fav = FavoritesRepository.shared.isFavorite(mediaId: kpId, mediaType: mediaType)
        }
        isFavorite = fav
    }

    func toggleFavorite() {
        guard let details = details else { return }
        guard let (mediaId, mediaType) = favoriteKey(for: details) else { return }

        if isFavorite {
            FavoritesRepository.shared.removeFromFavorites(mediaId: mediaId, mediaType: mediaType)
            if let kpId = details.ids?.kp?.description {
                FavoritesRepository.shared.removeFromFavorites(mediaId: kpId, mediaType: mediaType)
            }
            SlooshHaptics.selection()
            ToastManager.shared.show(title: "Удалено из избранного", icon: "heart.slash.fill", iconColor: .primary, duration: 2.0)
        } else {
            FavoritesRepository.shared.addToFavorites(
                mediaId: mediaId,
                mediaType: mediaType,
                title: details.title ?? details.originalTitle,
                posterUrl: details.poster ?? details.backdrop,
                rating: details.ratings?.tmdb ?? details.ratings?.kp,
                year: details.year?.description,
                genres: details.genres?.compactMap { GenreDto(id: $0.lowercased(), name: $0) },
                releaseDate: details.releaseDate
            )
            SlooshHaptics.like()
            ToastManager.shared.show(title: "Добавлено в избранное", icon: "heart.fill", iconColor: .primary, duration: 2.0)
        }
        isFavorite.toggle()
    }

    private func favoriteKey(for details: MediaDetailsDto) -> (String, String)? {
        guard let mediaId = details.id, !mediaId.isEmpty else { return nil }
        let type = (details.type?.lowercased() == "tv" || details.type?.lowercased() == "series") ? "tv" : "movie"
        return (mediaId, type)
    }

    func fetchSources(
        kpId: Int,
        tmdbId: Int? = nil,
        imdbId: String? = nil,
        title: String,
        originalTitle: String? = nil,
        year: Int? = nil,
        isTv: Bool? = nil
    ) async {
        let isTvResolved: Bool = {
            if let isTv = isTv { return isTv }
            if let type = details?.type?.lowercased() {
                if type == "tv" || type == "serial" || type == "series" { return true }
                if type == "movie" { return false }
            }
            if let seasons = details?.seasons, !seasons.isEmpty { return true }
            return false
        }()

        let effectiveTmdbId = tmdbId ?? details?.externalIds?.tmdb ?? details?.ids?.tmdb ?? Int(details?.id ?? "")
        let effectiveImdbId = imdbId ?? details?.externalIds?.imdb ?? details?.ids?.imdb
        let effectiveTitle = title.isEmpty ? (details?.title ?? "") : title
        let effectiveOriginal = originalTitle ?? details?.originalTitle
        let effectiveYear = year ?? details?.year

        let baseKey = kpId > 0 ? "kp_\(kpId)" : (effectiveTmdbId.map { "tmdb_\($0)" } ?? "")
        let typeSuffix = isTvResolved ? "_tv" : "_movie"
        let cacheKey = baseKey.isEmpty ? "" : (baseKey + typeSuffix)
        PlaybackAnalyticsService.shared.preloadVoiceoverStats(mediaKey: baseKey)

        sourceFetchGeneration += 1
        let generation = sourceFetchGeneration

        // Кэш на 5 минут — повторный тап «Смотреть» возвращает результат мгновенно
        if !cacheKey.isEmpty, let cached = sourcesCache[cacheKey], cached.expiresAt > Date() {
            sourceResultWrapper = cached.wrapper
            isFetchingSources = false
            hasFinishedSourceFetch = true
            return
        }

        sourceResultWrapper = nil
        isFetchingSources = true
        hasFinishedSourceFetch = false

        let validKp = kpId > 0 ? kpId : (self.details?.ids?.kp ?? self.details?.externalIds?.kp)
        let resolvedKp = kpId > 0 ? kpId : (effectiveTmdbId ?? 0)
        let preferredSourceRaw = UserDefaults.standard.string(forKey: "preferredStreamSource") ?? MediaStreamSource.source1.rawValue
        let preferCollaps = (MediaStreamSource(rawValue: preferredSourceRaw) == .source2)

        @MainActor
        final class FetchState {
            var allohaResult: AllohaApiResult?
            var collapsResult: CollapsParser.ParseResult?
            var allohaFinished = false
            var collapsFinished = false
            var unlocked = false
        }
        let state = FetchState()

        @MainActor
        func publishSnapshot() {
            guard !Task.isCancelled, self.sourceFetchGeneration == generation else { return }
            let wrapper = SourceResultWrapper(
                allohaResult: state.allohaResult,
                collapsResult: state.collapsResult,
                kpId: resolvedKp
            )
            self.sourceResultWrapper = wrapper
            if !cacheKey.isEmpty && (state.allohaResult != nil || state.collapsResult != nil) {
                sourcesCache[cacheKey] = (wrapper: wrapper, expiresAt: Date().addingTimeInterval(sourcesCacheTtl))
            }
        }

        @MainActor
        func unlockIfReady() {
            guard !Task.isCancelled, self.sourceFetchGeneration == generation, !state.unlocked else { return }
            let bothDone = state.allohaFinished && state.collapsFinished
            let preferredReady = preferCollaps
                ? (state.collapsFinished && state.collapsResult != nil)
                : (state.allohaFinished && state.allohaResult != nil)
            if bothDone || preferredReady {
                state.unlocked = true
                isFetchingSources = false
                hasFinishedSourceFetch = true
            }
        }

        // Если предпочитаемый источник задерживается дольше 0.9s, а второй уже принес рабочие данные — открываем шторку сразу
        let graceUnlockTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard let self, !Task.isCancelled, self.sourceFetchGeneration == generation, !state.unlocked else { return }
            if state.allohaResult != nil || state.collapsResult != nil {
                state.unlocked = true
                self.isFetchingSources = false
                self.hasFinishedSourceFetch = true
            }
        }

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                var raw = try? await AllohaRepository.shared.fetchByKpId(
                    kpId: kpId,
                    tmdbId: effectiveTmdbId,
                    imdbId: effectiveImdbId,
                    title: effectiveTitle,
                    originalTitle: effectiveOriginal,
                    year: effectiveYear,
                    isTv: isTvResolved
                )
                if let al = raw {
                    if !isTvResolved && al.isSerial { raw = nil }
                    else if isTvResolved && !al.isSerial { raw = nil }
                }
                await MainActor.run {
                    guard !Task.isCancelled, self.sourceFetchGeneration == generation else { return }
                    state.allohaResult = raw
                    state.allohaFinished = true
                    publishSnapshot()
                    unlockIfReady()
                }
            }

            group.addTask {
                var raw = try? await CollapsRepository.shared.fetchMedia(
                    kpId: validKp,
                    imdbId: effectiveImdbId,
                    title: effectiveTitle,
                    isTv: isTvResolved
                )
                if let col = raw {
                    if !isTvResolved && col.apiResult.isSerial { raw = nil }
                    else if isTvResolved && !col.apiResult.isSerial { raw = nil }
                }
                await MainActor.run {
                    guard !Task.isCancelled, self.sourceFetchGeneration == generation else { return }
                    state.collapsResult = raw
                    state.collapsFinished = true
                    publishSnapshot()
                    unlockIfReady()
                }
            }
        }

        graceUnlockTask.cancel()
        guard !Task.isCancelled, sourceFetchGeneration == generation else { return }
        publishSnapshot()
        isFetchingSources = false
        hasFinishedSourceFetch = true
    }

    private func preferredAllohaTranslation(from movie: AllohaMovie) -> AllohaTranslation? {
        let kpId = details?.ids?.kp ?? details?.externalIds?.kp ?? 0
        let tmdbId = details?.externalIds?.tmdb ?? details?.ids?.tmdb
        let mediaKey = kpId > 0 ? "kp_\(kpId)" : (tmdbId.map { "tmdb_\($0)" } ?? "")
        let savedTitleName = !mediaKey.isEmpty
            ? PlaybackProgressStore.shared.loadLastVoiceover(mediaKey: mediaKey, source: "alloha")
            : nil
        let community = PlaybackAnalyticsService.shared.cachedCommunityPopularVoices(for: mediaKey)
        return bestTranslation(
            in: movie.translations,
            preferredName: savedTitleName,
            communityPopularVoices: community
        )
    }
}

// MARK: - Crew / Creators Section

private struct CrewSection: View {
    let crew: [CrewMemberDto]
    var namespace: Namespace.ID? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Создатели")
                .detailHeading()
                .backdropForeground()
                .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(crew) { member in
                        let transitionID = "crew_\(member.id)"
                        NavigationLink(
                            destination: PersonDetailView(
                                personId: member.id,
                                initialName: member.name,
                                initialPhoto: member.photo,
                                navigationTransitionID: transitionID,
                                navigationTransitionNamespace: namespace
                            )
                        ) {
                            CreditCardView(
                                name: member.name, role: member.role, photo: member.photo,
                                transitionID: transitionID, namespace: namespace
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }
}

// MARK: - Cast / Actors Section

private struct ActorsSection: View {
    let cast: [CastMemberDto]
    var namespace: Namespace.ID? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Актёры")
                .detailHeading()
                .backdropForeground()
                .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(cast) { actor in
                        let transitionID = "actor_\(actor.id)"
                        NavigationLink(
                            destination: PersonDetailView(
                                personId: actor.id,
                                initialName: actor.name,
                                initialPhoto: actor.photo,
                                navigationTransitionID: transitionID,
                                navigationTransitionNamespace: namespace
                            )
                        ) {
                            CreditCardView(
                                name: actor.name, role: actor.character, photo: actor.photo,
                                transitionID: transitionID, namespace: namespace
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }
}

private struct CreditCardView: View {
    let name: String
    let role: String?
    let photo: String?
    let transitionID: String
    let namespace: Namespace.ID?

    @ScaledMetric(relativeTo: .footnote) private var captionWidth: CGFloat = 96
    private let diameter: CGFloat = 80

    @State private var hasBeenVisible = false

    var body: some View {
        VStack(spacing: 5) {
            // Measure actual captions across the row without fetching offscreen photos.
            Color.clear
                .frame(width: diameter, height: diameter)
                .overlay {
                    if hasBeenVisible { portrait }
                }
                .onScrollVisibilityChange(threshold: 0.01) { visible in
                    if visible { hasBeenVisible = true }
                }
                .optionalCardZoomTransitionSource(id: transitionID, in: namespace, cornerRadius: diameter / 2)
                .accessibilityHidden(true)

            VStack(spacing: 1) {
                Text(name)
                    .font(.footnote.weight(.semibold).leading(.tight))
                    .foregroundStyle(.primary)
                if let role = role?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty {
                    Text(role)
                        .font(.caption.leading(.tight))
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .allowsTightening(true)
            .minimumScaleFactor(0.85)
            .frame(width: max(diameter, captionWidth))
            .fixedSize(horizontal: false, vertical: true)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var portrait: some View {
        AsyncCachedImage(url: photo.flatMap { URL(string: $0) }) {
            PosterShimmerPlaceholder(cornerRadius: .infinity, seed: photo)
        } content: { image in
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: diameter, height: diameter)
                .clipShape(Circle())
        } fallback: {
            Circle()
                .fill(Color.white.opacity(0.08))
                .overlay {
                    Image(systemName: "person.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(Color.white.opacity(0.35))
                }
        }
        .frame(width: diameter, height: diameter)
    }
}

// MARK: - Trailers Section

private struct TrailersSection: View {
    let trailers: [TrailerVideoDto]
    let onSelect: (TrailerVideoDto) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Трейлеры")
                .detailHeading()
                .backdropForeground()
                .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(trailers) { trailer in
                        Button {
                            onSelect(trailer)
                        } label: {
                            TrailerCardView(trailer: trailer)
                        }
                        .buttonStyle(.glassPress)
                    }
                }
                .padding(.horizontal)
            }
        }
    }
}

private struct TrailerCardView: View {
    let trailer: TrailerVideoDto

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .center) {
                if let url = trailer.thumbnailUrl {
                    AsyncCachedImage(
                        url: url,
                        maxPixelSize: 800,
                        revealStyle: .vignetteMaterialize(cornerRadius: 14)
                    ) {
                        PosterShimmerPlaceholder(cornerRadius: 14, seed: url.absoluteString)
                            .frame(width: 220, height: 124)
                    } content: { image in
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 220, height: 124)
                            .clipped()
                            .overlay(thumbnailDecoration)
                    } fallback: {
                        fallbackThumbnail
                    }
                } else {
                    fallbackThumbnail
                }

                // Centered Liquid Glass Play Badge
                Image(systemName: "play.fill")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .glassForeground()
                    .frame(width: 42, height: 42)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .shadow(color: Color.black.opacity(0.35), radius: 6, x: 0, y: 3)
            }
            .frame(width: 220, height: 124)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: Color.black.opacity(0.2), radius: 6, x: 0, y: 3)

            Text(trailer.name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(width: 220, alignment: .leading)
        }
    }

    private var thumbnailDecoration: some View {
        LinearGradient(colors: [.clear, .black.opacity(0.45)], startPoint: .center, endPoint: .bottom)
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
            }
    }

    private var fallbackThumbnail: some View {
        ZStack {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(width: 220, height: 124)
            Image(systemName: "film")
                .font(.system(size: 28))
                .foregroundStyle(Color.white.opacity(0.35))
        }
        .overlay(thumbnailDecoration)
    }
}

// MARK: - Franchise & Studio Sections

private struct FranchiseCollectionSection: View {
    let collection: MovieCollectionDto
    var onDirectPlay: ((MediaDto) -> Void)? = nil

    var body: some View {
        if let parts = collection.parts, !parts.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Все части франшизы")
                        .detailHeading()
                        .backdropForeground()
                    if let name = collection.name, !name.isEmpty {
                        Text(name)
                            .font(.system(size: 13, weight: .medium))
                            .backdropForeground(opacity: 0.65)
                    }
                }
                .padding(.horizontal)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(parts) { part in
                            NavigationLink(destination: DetailsView(movieId: part.id, mediaType: "movie", navigationTransitionID: nil, navigationTransitionNamespace: nil)) {
                                MoviePosterCard(movie: part)
                                    .frame(width: 120)
                            }
                            .buttonStyle(.cardPress)
                            .contextMenu {
                                Group {
                                    Button {
                                        onDirectPlay?(part)
                                    } label: {
                                        Label("Смотреть", systemImage: "play.fill")
                                    }
                                    NavigationLink(destination: DetailsView(movieId: part.id, mediaType: "movie", navigationTransitionID: nil, navigationTransitionNamespace: nil)) {
                                        Label("Подробнее", systemImage: "info.circle")
                                    }
                                }
                                .tint(nil)
                            }
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }
}

private struct RelatedStudioSection: View {
    let response: RelatedStudioResponse
    var onDirectPlay: ((MediaDto) -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let items = response.allItems
        if !items.isEmpty {
            let brand = response.brand
            let headingLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 8))
            VStack(alignment: .leading, spacing: 12) {
                headingLayout {
                    Text("Другие релизы")
                        .detailHeading()
                        .backdropForeground()
                    if let label = response.label, !label.isEmpty, let brand {
                        NavigationLink(destination: StudioCatalogView(brand: brand)) {
                            StudioBrandRelatedLabel(brand: brand, title: label)
                        }
                        .buttonStyle(.wordmarkPress)
                        .accessibilityLabel(Text(label))
                    }
                }
                .padding(.horizontal)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(items, id: \.artworkIdentifier) { movie in
                            NavigationLink(destination: DetailsView(movieId: movie.id, mediaType: movie.type, navigationTransitionID: nil, navigationTransitionNamespace: nil, initialStudio: brand)) {
                                MoviePosterCard(movie: movie)
                                    .frame(width: 120)
                            }
                            .buttonStyle(.cardPress)
                            .contextMenu {
                                Group {
                                    Button {
                                        onDirectPlay?(movie)
                                    } label: {
                                        Label("Смотреть", systemImage: "play.fill")
                                    }
                                    NavigationLink(destination: DetailsView(movieId: movie.id, mediaType: movie.type, navigationTransitionID: nil, navigationTransitionNamespace: nil, initialStudio: brand)) {
                                        Label("Подробнее", systemImage: "info.circle")
                                    }
                                }
                                .tint(nil)
                            }
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }
}

// MARK: - Similar Media Section

private struct SimilarMediaSection: View {
    let title: String
    let items: [MediaDto]
    var onDirectPlay: ((MediaDto) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .detailHeading()
                .backdropForeground()
                .padding(.horizontal)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(items, id: \.artworkIdentifier) { item in
                        NavigationLink(destination: DetailsView(movieId: item.id, mediaType: item.type, navigationTransitionID: nil, navigationTransitionNamespace: nil)) {
                            MoviePosterCard(movie: item)
                                .frame(width: 120)
                        }
                        .buttonStyle(.cardPress)
                        .contextMenu {
                            Group {
                                Button {
                                    onDirectPlay?(item)
                                } label: {
                                    Label("Смотреть", systemImage: "play.fill")
                                }
                                NavigationLink(destination: DetailsView(movieId: item.id, mediaType: item.type, navigationTransitionID: nil, navigationTransitionNamespace: nil)) {
                                    Label("Подробнее", systemImage: "info.circle")
                                }
                            }
                            .tint(nil)
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
    }
}

struct BlurFadeScaleModifier: ViewModifier {
    let isBlurry: Bool
    func body(content: Content) -> some View {
        content
            .opacity(isBlurry ? 0 : 1)
            .blur(radius: isBlurry ? 8 : 0)
            .scaleEffect(isBlurry ? 0.9 : 1)
    }
}

extension AnyTransition {
    static var blurFadeScale: AnyTransition {
        .modifier(
            active: BlurFadeScaleModifier(isBlurry: true),
            identity: BlurFadeScaleModifier(isBlurry: false)
        )
    }
}
