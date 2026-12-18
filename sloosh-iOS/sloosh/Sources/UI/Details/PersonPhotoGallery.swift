import SwiftUI
import Photos
import UIKit

@MainActor
enum PersonPhotoActions {
    static func savePhotoToLibrary(_ urlString: String) async {
        guard let rawUrl = URL(string: urlString) else { return }
        let effectiveUrl = ImageCache.resolveEffectiveUrl(rawUrl) ?? rawUrl
        do {
            let image: UIImage
            if let cached = ImageCache.shared.image(forKey: effectiveUrl.absoluteString) {
                image = cached
            } else {
                var request = URLRequest(url: effectiveUrl, cachePolicy: .returnCacheDataElseLoad)
                request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                let (data, _) = try await ImageCache.session.data(for: request)
                guard let decoded = UIImage(data: data) else {
                    ToastManager.shared.show(title: "Не удалось загрузить фото", icon: "xmark.circle")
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
            ToastManager.shared.show(title: "Ошибка при сохранении", icon: "xmark.circle")
        }
    }

    static func sharePhotoUrl(_ urlString: String) {
        guard let rawUrl = URL(string: urlString) else { return }
        let effectiveUrl = ImageCache.resolveEffectiveUrl(rawUrl) ?? rawUrl
        var items: [Any] = []
        if let cached = ImageCache.shared.image(forKey: effectiveUrl.absoluteString) {
            items.append(cached)
        } else if let data = URLCache.shared.cachedResponse(for: URLRequest(url: effectiveUrl))?.data,
           let img = UIImage(data: data) {
            items.append(img)
        } else {
            items.append(effectiveUrl)
        }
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

}

// MARK: - Full-Screen Photo Gallery Viewer

struct PersonPhotoGalleryView: View {
    let photos: [String]
    @Binding var currentIndex: Int
    let onDismiss: () -> Void

    @State private var showControls: Bool = true
    @State private var isTransitionFinished: Bool = false

    var body: some View {
        ZStack {
            // Native UIKit Pager with edge-to-edge images and pinch-to-zoom
            PhotoGalleryPagerRepresentable(
                photos: photos,
                currentIndex: $currentIndex,
                onSingleTap: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showControls.toggle()
                    }
                }
            )
            .ignoresSafeArea()

            // Floating Controls Overlay (aligned with standard screen navigation)
            VStack(spacing: 0) {
                // Top Bar
                HStack {
                    TelegramGlassIconButton(systemName: "chevron.left") {
                        withAnimation(.easeOut(duration: 0.15)) {
                            isTransitionFinished = false
                        }
                        onDismiss()
                    }

                    Spacer()

                    if photos.count > 1 {
                        Text("\(currentIndex + 1) из \(photos.count)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: Capsule())
                    }

                    Spacer()

                    TelegramGlassIconButton(systemName: "square.and.arrow.up") {
                        PersonPhotoActions.sharePhotoUrl(photos[currentIndex])
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)

                Spacer()

                // Bottom Bar
                Button {
                    let photo = photos[currentIndex]
                    Task { await PersonPhotoActions.savePhotoToLibrary(photo) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 18, weight: .semibold))
                        Text("Сохранить в Фото")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .glassForeground()
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .shadow(color: .black.opacity(0.35), radius: 10, x: 0, y: 5)
                }
                .buttonStyle(.plain)
                .padding(.bottom, 12)
            }
            .opacity((isTransitionFinished && showControls) ? 1.0 : 0.0)
            .allowsHitTesting(isTransitionFinished && showControls)
            .animation(.easeInOut(duration: 0.2), value: showControls)
            .animation(.easeInOut(duration: 0.25), value: isTransitionFinished)
        }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .statusBarHidden(!showControls)
        .persistentSystemOverlays(showControls ? .visible : .hidden)
        .presentationBackground(Color.black.opacity(isTransitionFinished ? 1.0 : 0.0))
        .onAppear {
            withAnimation(.easeIn(duration: 0.28).delay(0.06)) {
                isTransitionFinished = true
            }
        }
    }
}

// MARK: - Native UIKit Photo Pager Representable

private struct PhotoGalleryPagerRepresentable: UIViewControllerRepresentable {
    let photos: [String]
    @Binding var currentIndex: Int
    let onSingleTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> PhotoGalleryContainerViewController {
        let vc = PhotoGalleryContainerViewController(
            photos: photos,
            initialIndex: currentIndex
        )
        vc.onIndexChanged = { newIndex in
            context.coordinator.parent.currentIndex = newIndex
        }
        vc.onSingleTap = onSingleTap
        return vc
    }

    func updateUIViewController(_ uiViewController: PhotoGalleryContainerViewController, context: Context) {
        if uiViewController.currentIndex != currentIndex {
            uiViewController.goTo(index: currentIndex, animated: true)
        }
    }

    class Coordinator {
        var parent: PhotoGalleryPagerRepresentable
        init(_ parent: PhotoGalleryPagerRepresentable) {
            self.parent = parent
        }
    }
}

// MARK: - Photo Gallery Container View Controller

private final class PhotoGalleryContainerViewController: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    let photos: [String]
    var currentIndex: Int
    let initialIndex: Int

    var onIndexChanged: ((Int) -> Void)?
    var onSingleTap: (() -> Void)?

    private var pageViewController: UIPageViewController?

    init(photos: [String], initialIndex: Int) {
        self.photos = photos
        self.currentIndex = initialIndex
        self.initialIndex = initialIndex
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        let pvc = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 20]
        )
        pvc.dataSource = self
        pvc.delegate = self

        addChild(pvc)
        pvc.view.backgroundColor = .clear
        pvc.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pvc.view)
        NSLayoutConstraint.activate([
            pvc.view.topAnchor.constraint(equalTo: view.topAnchor),
            pvc.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pvc.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pvc.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        pvc.didMove(toParent: self)
        self.pageViewController = pvc

        if photos.indices.contains(currentIndex) {
            let initialVC = makePhotoPageVC(index: currentIndex)
            pvc.setViewControllers([initialVC], direction: .forward, animated: false)
        }
    }

    var currentPhotoVC: PhotoPageViewController? {
        return pageViewController?.viewControllers?.first as? PhotoPageViewController
    }

    func goTo(index: Int, animated: Bool) {
        guard photos.indices.contains(index) else { return }
        guard isViewLoaded, let pvc = pageViewController else {
            currentIndex = index
            return
        }
        if let current = currentPhotoVC, current.pageIndex == index {
            self.currentIndex = index
            return
        }
        let direction: UIPageViewController.NavigationDirection = index >= currentIndex ? .forward : .reverse
        currentIndex = index
        let vc = makePhotoPageVC(index: index)
        pvc.setViewControllers([vc], direction: direction, animated: animated)
    }

    private func makePhotoPageVC(index: Int) -> PhotoPageViewController {
        let vc = PhotoPageViewController(photoUrl: photos[index], pageIndex: index)
        vc.onSingleTap = { [weak self] in
            self?.onSingleTap?()
        }
        return vc
    }

    // MARK: - UIPageViewControllerDataSource

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        guard let current = viewController as? PhotoPageViewController else { return nil }
        let targetIndex = current.pageIndex - 1
        guard targetIndex >= 0, targetIndex < photos.count else { return nil }
        return makePhotoPageVC(index: targetIndex)
    }

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        guard let current = viewController as? PhotoPageViewController else { return nil }
        let targetIndex = current.pageIndex + 1
        guard targetIndex >= 0, targetIndex < photos.count else { return nil }
        return makePhotoPageVC(index: targetIndex)
    }

    // MARK: - UIPageViewControllerDelegate

    func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        if completed, let current = pageViewController.viewControllers?.first as? PhotoPageViewController {
            currentIndex = current.pageIndex
            onIndexChanged?(current.pageIndex)
        }
    }
}

// MARK: - Photo Page View Controller (Zoomable & Padded Edge-to-Edge)

private final class PhotoPageViewController: UIViewController, UIScrollViewDelegate {
    let photoUrl: String
    let pageIndex: Int
    var onSingleTap: (() -> Void)?

    let scrollView = UIScrollView()
    let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private var loadTask: Task<Void, Never>?

    var isZoomed: Bool {
        return scrollView.zoomScale > 1.05
    }

    init(photoUrl: String, pageIndex: Int) {
        self.photoUrl = photoUrl
        self.pageIndex = pageIndex
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        // True edge-to-edge full-screen scroll view
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.bouncesZoom = true
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .clear
        view.addSubview(scrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        scrollView.addSubview(imageView)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])

        setupGestures()
        loadImage()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if scrollView.zoomScale <= 1.01 {
            updateImageLayout()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if scrollView.zoomScale > 1.0 {
            scrollView.zoomScale = 1.0
            centerImage()
            scrollView.panGestureRecognizer.isEnabled = false
        }
    }

    deinit {
        loadTask?.cancel()
    }

    private func setupGestures() {
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)

        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(singleTap)
    }

    @objc private func handleSingleTap(_ gesture: UITapGestureRecognizer) {
        onSingleTap?()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.05 {
            scrollView.setZoomScale(1.0, animated: true)
            scrollView.panGestureRecognizer.isEnabled = false
        } else {
            scrollView.panGestureRecognizer.isEnabled = true
            let touchPoint = gesture.location(in: imageView)
            let targetScale: CGFloat = 2.5
            let targetW = scrollView.bounds.width / targetScale
            let targetH = scrollView.bounds.height / targetScale
            let zoomRect = CGRect(
                x: touchPoint.x - targetW / 2,
                y: touchPoint.y - targetH / 2,
                width: targetW,
                height: targetH
            )
            scrollView.zoom(to: zoomRect, animated: true)
        }
    }

    // MARK: - UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        return imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImage()
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        scrollView.panGestureRecognizer.isEnabled = true
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        if scale <= 1.01 {
            scrollView.zoomScale = 1.0
            centerImage()
            scrollView.panGestureRecognizer.isEnabled = false
        } else {
            scrollView.panGestureRecognizer.isEnabled = true
        }
    }

    private func centerImage() {
        let boundsSize = scrollView.bounds.size
        var frameToCenter = imageView.frame

        if frameToCenter.size.width < boundsSize.width {
            frameToCenter.origin.x = (boundsSize.width - frameToCenter.size.width) / 2
        } else {
            frameToCenter.origin.x = 0
        }

        if frameToCenter.size.height < boundsSize.height {
            frameToCenter.origin.y = (boundsSize.height - frameToCenter.size.height) / 2
        } else {
            frameToCenter.origin.y = 0
        }

        imageView.frame = frameToCenter
    }

    func updateImageLayout() {
        guard let image = imageView.image else { return }
        let boundsSize = view.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }

        let imgSize = image.size
        guard imgSize.width > 0, imgSize.height > 0 else { return }

        let savedTransform = imageView.transform
        imageView.transform = .identity

        scrollView.zoomScale = 1.0
        let scale = min(boundsSize.width / imgSize.width, boundsSize.height / imgSize.height)
        let fitW = imgSize.width * scale
        let fitH = imgSize.height * scale

        imageView.frame = CGRect(x: 0, y: 0, width: fitW, height: fitH)
        scrollView.contentSize = CGSize(width: fitW, height: fitH)
        centerImage()
        scrollView.panGestureRecognizer.isEnabled = false

        imageView.transform = savedTransform
    }

    private func resolveEffectiveUrl(_ targetUrl: URL) -> URL {
        return ImageCache.resolveEffectiveUrl(targetUrl) ?? targetUrl
    }

    private func loadImage() {
        guard let url = URL(string: photoUrl) else { return }
        let effectiveUrl = resolveEffectiveUrl(url)

        if let cached = ImageCache.shared.image(forKey: effectiveUrl.absoluteString) {
            imageView.image = cached
            updateImageLayout()
            return
        }

        spinner.startAnimating()
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            let img = await ImageCache.shared.loadImage(
                url: effectiveUrl,
                resolveEffective: false,
                cachePolicy: .returnCacheDataElseLoad,
                maxPixelSize: 1440,
                allowRetry: true
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.spinner.stopAnimating()
                if let img {
                    self?.imageView.image = img
                    self?.updateImageLayout()
                }
            }
        }
    }
}
