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
    @Environment(\.dismiss) private var dismiss
    @State private var showsControls = true

    var body: some View {
        PortraitPager(photos: photos, currentIndex: $currentIndex) {
            withAnimation(.easeOut(duration: 0.18)) { showsControls.toggle() }
        }
        .ignoresSafeArea()
        .background(Color.black.ignoresSafeArea())
        .presentationBackground(.black)
        .overlay(alignment: .top) {
            if showsControls {
                HStack {
                    Button("Закрыть", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .controlSize(.large)
                    Spacer()
                    if photos.count > 1 {
                        Text("\(currentIndex + 1) из \(photos.count)")
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .glassEffect(in: Capsule())
                    }
                    Spacer()
                    Menu {
                        Button("Сохранить в Фото", systemImage: "photo.badge.arrow.down") {
                            let photo = photos[currentIndex]
                            Task { await PersonPhotoActions.savePhotoToLibrary(photo) }
                        }
                        Button("Поделиться", systemImage: "square.and.arrow.up") {
                            PersonPhotoActions.sharePhotoUrl(photos[currentIndex])
                        }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 44, height: 44)
                            .glassEffect(.regular.interactive(), in: Circle())
                    }
                    .accessibilityLabel("Действия с фото")
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }
        }
        .statusBarHidden(!showsControls)
        .persistentSystemOverlays(showsControls ? .visible : .hidden)
    }
}

// The snapshot is immutable while presented. The pager owns swipes and only
// publishes a selection after a completed transition, including interactive ones.
private struct PortraitPager: UIViewControllerRepresentable {
    let photos: [String]
    @Binding var currentIndex: Int
    let toggleControls: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal,
                                         options: [.interPageSpacing: 12])
        pager.view.backgroundColor = .black
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        if let page = context.coordinator.page(currentIndex) {
            pager.setViewControllers([page], direction: .forward, animated: false)
        }
        return pager
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PortraitPager
        init(_ parent: PortraitPager) { self.parent = parent }

        func page(_ index: Int) -> PortraitPage? {
            guard parent.photos.indices.contains(index) else { return nil }
            return PortraitPage(index: index, photo: parent.photos[index]) { [weak self] in
                self?.parent.toggleControls()
            }
        }

        func pageViewController(_ pager: UIPageViewController,
                                viewControllerBefore controller: UIViewController) -> UIViewController? {
            guard let current = controller as? PortraitPage else { return nil }
            return page(current.index - 1)
        }

        func pageViewController(_ pager: UIPageViewController,
                                viewControllerAfter controller: UIViewController) -> UIViewController? {
            guard let current = controller as? PortraitPage else { return nil }
            return page(current.index + 1)
        }

        func pageViewController(_ pager: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            if completed, let page = pager.viewControllers?.first as? PortraitPage {
                parent.currentIndex = page.index
            }
        }
    }
}

private final class PortraitPage: UIViewController {
    let index: Int
    private let photo: String
    private let toggleControls: () -> Void
    private let spinner = UIActivityIndicatorView(style: .large)
    private let retry = UIButton(type: .system)
    private var zoomView: PortraitScrollView?
    private var loadTask: Task<Void, Never>?

    init(index: Int, photo: String, toggleControls: @escaping () -> Void) {
        self.index = index
        self.photo = photo
        self.toggleControls = toggleControls
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }
    deinit { loadTask?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        retry.configuration = .glass()
        retry.setTitle("Повторить загрузку фото", for: .normal)
        retry.addTarget(self, action: #selector(loadPhoto), for: .touchUpInside)
        for control in [spinner, retry] as [UIView] {
            control.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(control)
            NSLayoutConstraint.activate([
                control.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                control.centerYAnchor.constraint(equalTo: view.centerYAnchor)
            ])
        }
        loadPhoto()
    }

    @objc private func loadPhoto() {
        retry.isHidden = true
        spinner.startAnimating()
        let url = URL(string: photo)
        loadTask = Task { [weak self] in
            var image: UIImage?
            if let url { image = await ImageCache.shared.loadImage(url: url, maxPixelSize: 2048) }
            guard !Task.isCancelled, let self else { return }
            spinner.stopAnimating()
            guard let image else {
                retry.isHidden = false
                return
            }
            // Only the floating controls respect the safe area. The photo must
            // extend behind the status bar and home indicator at every scale.
            let scroll = PortraitScrollView(image: image)
            scroll.toggleControls = toggleControls
            scroll.frame = view.bounds
            scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(scroll)
            zoomView = scroll
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        zoomView?.setZoomScale(1, animated: false)
    }
}

private final class PortraitScrollView: UIScrollView, UIScrollViewDelegate {
    private let portrait: UIImageView
    private var fittedBounds = CGSize.zero
    var toggleControls: (() -> Void)?

    init(image: UIImage) {
        portrait = UIImageView(image: image)
        super.init(frame: .zero)
        delegate = self
        maximumZoomScale = 4
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        scrollsToTop = false
        panGestureRecognizer.isEnabled = false
        addSubview(portrait)

        let double = UITapGestureRecognizer(target: self, action: #selector(zoomAtTap(_:)))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: self, action: #selector(toggle))
        single.require(toFail: double)
        addGestureRecognizer(single)
        addGestureRecognizer(double)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Panning also triggers layout. Only refit on actual viewport changes.
        let size = bounds.size
        guard size != fittedBounds, size.width > 0, size.height > 0,
              let original = portrait.image?.size, original.width > 0, original.height > 0 else { return }
        fittedBounds = size
        setZoomScale(1, animated: false)
        let ratio = min(size.width / original.width, size.height / original.height)
        let fit = CGSize(width: original.width * ratio, height: original.height * ratio)
        portrait.frame = CGRect(origin: .zero, size: fit)
        contentSize = fit
        centerPortrait()
        contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
    }

    private func centerPortrait() {
        let x = max(0, (bounds.width - portrait.frame.width) / 2)
        let y = max(0, (bounds.height - portrait.frame.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { portrait }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerPortrait()
        // At fit scale the outer pager owns horizontal swipes.
        panGestureRecognizer.isEnabled = zoomScale > 1
    }

    @objc private func toggle() { toggleControls?() }

    @objc private func zoomAtTap(_ tap: UITapGestureRecognizer) {
        if zoomScale > 1 {
            setZoomScale(1, animated: true)
            return
        }
        let point = tap.location(in: portrait)
        guard portrait.bounds.contains(point) else { return }
        let width = bounds.width / 2.5
        let height = bounds.height / 2.5
        zoom(to: CGRect(x: point.x - width / 2, y: point.y - height / 2,
                        width: width, height: height), animated: true)
    }
}
