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
        TabView(selection: $currentIndex) {
            ForEach(Array(photos.enumerated()), id: \.element) { index, photo in
                PortraitPage(photo: photo, isCurrent: currentIndex == index) {
                    withAnimation(.easeOut(duration: 0.18)) { showsControls.toggle() }
                }
                .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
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

private struct PortraitPage: View {
    let photo: String
    let isCurrent: Bool
    let toggleControls: () -> Void
    @State private var retry = 0

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        // Keep the UIKit scroll view out of the poster shader's render pass.
        Group {
            if let image {
                ZoomablePortrait(image: image, isCurrent: isCurrent, toggleControls: toggleControls)
            } else if failed {
                VStack(spacing: 16) {
                    Text("Не удалось загрузить фото")
                    Button("Повторить") { retry += 1 }.buttonStyle(.glass)
                }
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: retry) {
            guard image == nil, let url = URL(string: photo) else { return }
            failed = false
            let loaded = await ImageCache.shared.loadImage(url: url, maxPixelSize: 2048)
            guard !Task.isCancelled else { return }
            image = loaded
            failed = loaded == nil
        }
    }
}

private struct ZoomablePortrait: UIViewRepresentable {
    let image: UIImage
    let isCurrent: Bool
    let toggleControls: () -> Void

    func makeUIView(context: Context) -> PortraitScrollView {
        PortraitScrollView(image: image)
    }

    func updateUIView(_ view: PortraitScrollView, context: Context) {
        view.toggleControls = toggleControls
        if !isCurrent { view.setZoomScale(1, animated: false) }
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
