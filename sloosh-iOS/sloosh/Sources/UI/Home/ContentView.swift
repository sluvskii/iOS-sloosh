import SwiftUI
import UIKit

private enum AppTab: Hashable {
    case home
    case search
    case clips
    case messenger

    static var chatDestination: AppTab { MomentsFeature.isEnabled ? .clips : .messenger }
    case continueWatching
    case profile
}

struct ContentView: View {
    @AppStorage("tabBarShowsLabels") private var tabBarShowsLabels = false
    @AppStorage("tabBarMinimizeOnScroll") private var tabBarMinimizeOnScroll = true
    @State private var selectedTab: AppTab = .home
    @ObservedObject private var deepLinkManager = DeepLinkManager.shared
    @ObservedObject private var authRepo = AuthRepository.shared
    @ObservedObject private var messengerRepo = MessengerRepository.shared
    @ObservedObject private var watchPartyRepo = WatchPartyRepository.shared
    @ObservedObject private var miniPlayer = PlayerMiniSessionManager.shared
    @State private var loadedAvatarImage: UIImage? = resolveInitialAvatar(for: AuthRepository.shared.currentUser)
    @State private var avatarVersion: Int = 0
    @State private var activePlayerConfig: PlayerConfig? = nil
    @State private var presentedSwipeRoom: WatchPartySwipePresentation? = nil
    @State private var swipePresentationTask: Task<Void, Never>? = nil
    @State private var contentSafeAreaInsets: EdgeInsets = EdgeInsets()
    @State private var snowfallMotion = SnowfallMotionSource()
    @Environment(\.colorScheme) private var colorScheme
    private static let renderedTabAvatarCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 16
        return cache
    }()

    @ViewBuilder
    private func tabLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        if tabBarShowsLabels {
            Label(title, systemImage: systemImage)
        } else {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
        }
    }

    @ViewBuilder
    private func profileTabLabel() -> some View {
        if authRepo.isAuthenticated, let user = authRepo.currentUser {
            let currentAvatar = loadedAvatarImage ?? Self.resolveInitialAvatar(for: user)
            let isSelected = selectedTab == .profile
            let avatarSourceTag = currentAvatar.map {
                let kind = (loadedAvatarImage === $0) ? "r" : "i"
                return kind + String(ObjectIdentifier($0).hashValue)
            } ?? ("n_" + user.avatarInitials)
            let cacheKey = [
                user.id,
                String(avatarVersion),
                avatarSourceTag,
                isSelected ? "1" : "0",
                colorScheme == .dark ? "d" : "l"
            ].joined(separator: "_") as NSString
            let avatar: UIImage = {
                if let hit = Self.renderedTabAvatarCache.object(forKey: cacheKey) {
                    return hit
                }
                let rendered = renderCircularAvatar(
                    from: currentAvatar,
                    initials: user.avatarInitials,
                    isSelected: isSelected
                )
                Self.renderedTabAvatarCache.setObject(rendered, forKey: cacheKey)
                return rendered
            }()
            if tabBarShowsLabels {
                Label {
                    Text("Профиль")
                } icon: {
                    Image(uiImage: avatar)
                        .renderingMode(.original)
                }
            } else {
                Label {
                    Text("Профиль")
                } icon: {
                    Image(uiImage: avatar)
                        .renderingMode(.original)
                }
                .labelStyle(.iconOnly)
            }
        } else {
            tabLabel("Профиль", systemImage: "person.fill")
        }
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                TabView(selection: $selectedTab) {
                    Tab(value: .home) {
                        HomeView()
                    } label: {
                        tabLabel("Главная", systemImage: "house.fill")
                    }
                    Tab(value: .search, role: .search) {
                        SearchView()
                    } label: {
                        tabLabel("Поиск", systemImage: "magnifyingglass")
                    }
                    if MomentsFeature.isEnabled {
                        Tab(value: .clips) {
                            ClipsFeedView(isSelected: selectedTab == .clips)
                                .id(authRepo.currentUser?.id)
                        } label: {
                            tabLabel("Моменты", systemImage: "sparkles.tv.fill")
                        }
                    } else {
                        Tab(value: .messenger) {
                            NavigationStack {
                                MessengerView()
                            }
                        } label: {
                            tabLabel("Чаты", systemImage: "bubble.left.and.bubble.right.fill")
                        }
                        .badge(authRepo.isAuthenticated ? messengerRepo.totalUnreadCount : 0)
                    }
                    Tab(value: .continueWatching) {
                        ContinueView()
                    } label: {
                        tabLabel("Продолжить", systemImage: "clock.arrow.circlepath")
                    }
                    Tab(value: .profile) {
                        ProfileView()
                    } label: {
                        profileTabLabel()
                            .id(avatarVersion)
                    }
                }
                // Cosmetic refreshes must not destroy navigation, sheets or
                // unconfirmed selections. Only an account switch resets tabs.
                .id(authRepo.currentUser?.id)
                .tabViewStyle(.tabBarOnly)
                .background {
                    if MomentsFeature.isEnabled && selectedTab == .home && activePlayerConfig == nil && !miniPlayer.isExpandedPresented {
                        ClipLandingPrefetch().id(authRepo.currentUser?.id)
                    }
                }
                .tabBarMinimizeBehavior(tabBarMinimizeOnScroll ? .onScrollDown : .never)
                .tint(Color.slooshAccent)
                .modifier(SnowfallScrollReaction(
                    motion: snowfallMotion,
                    isSuppressedByVideo: selectedTab == .clips
                        || activePlayerConfig != nil
                        || miniPlayer.isExpandedPresented
                ))
                .onChange(of: selectedTab) { _, newTab in
                    snowfallMotion.reset()
                    if MomentsFeature.isEnabled && newTab == .clips {
                        Task {
                            await ClipsRepository.shared.fetchFeed()
                        }
                    }
                }

                // Мягкий зимний снегопад (Metal-шейдер), скрывается на видео-вкладке и во время воспроизведения
                SnowfallOverlayView(
                    isSuppressedByVideo: selectedTab == .clips
                        || activePlayerConfig != nil
                        || miniPlayer.isExpandedPresented,
                    scrollMotion: snowfallMotion
                )
                
                let portraitTopInset = max(
                    contentSafeAreaInsets.top,
                    proxy.size.height > proxy.size.width ? proxy.safeAreaInsets.top : 0
                )
                if UIDevice.current.userInterfaceIdiom == .phone && portraitTopInset > 20 && selectedTab != .clips && !miniPlayer.isExpandedPresented && activePlayerConfig == nil {
                    // Telegram DeviceMetrics thresholds:
                    // Dynamic Island (iPhone 14 Pro/Max, 15, 16): statusBarHeight >= 54pt
                    // Standard Notch (iPhone X, XS, 11, 12, 13, 14): statusBarHeight >= 44pt
                    let isDynamicIsland = portraitTopInset >= 54
                    let topPadding: CGFloat = isDynamicIsland ? 11.5 : (portraitTopInset >= 44 ? 5.5 : 2.0)
                    let logoHeight: CGFloat = isDynamicIsland ? 11.0 : 12.0
                    let hPadding: CGFloat = isDynamicIsland ? 14.0 : 16.0

                    Image("LogoText")
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .foregroundColor(.black)
                        .frame(height: logoHeight)
                        .padding(.horizontal, hPadding)
                        .padding(.vertical, 5)
                        .background {
                            Capsule()
                                .fill(
                                    EllipticalGradient(
                                        stops: [
                                            .init(color: .white, location: 0.0),
                                            .init(color: Color.slooshAccent, location: 0.75)
                                        ],
                                        center: .center
                                    )
                                )
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, topPadding)
                        .ignoresSafeArea(edges: .top)
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: proxy.safeAreaInsets, initial: true) { _, newInsets in
                if proxy.size.height > proxy.size.width {
                    FloatingMiniPlayerGeometry.recordPortraitSafeArea(size: proxy.size, insets: newInsets)
                    if contentSafeAreaInsets != newInsets {
                        contentSafeAreaInsets = newInsets
                    }
                } else if contentSafeAreaInsets == EdgeInsets() {
                    contentSafeAreaInsets = newInsets
                }
            }
            .withToasts()
            .sheet(item: $presentedSwipeRoom, onDismiss: {
                let dismissedId = presentedSwipeRoom?.id
                if watchPartyRepo.pendingSwipeRoomPresentation?.id == dismissedId || dismissedId == nil {
                    watchPartyRepo.pendingSwipeRoomPresentation = nil
                }
            }) { presentation in
                WatchPartySwipeRoomSheet(presentation: presentation)
            }
            .onReceive(watchPartyRepo.$pendingSwipeRoomPresentation) { next in
                swipePresentationTask?.cancel()
                swipePresentationTask = nil
                guard let next else {
                    presentedSwipeRoom = nil
                    return
                }
                if presentedSwipeRoom?.id == next.id {
                    return
                }
                let hasCoverActive = (activePlayerConfig != nil || miniPlayer.isExpandedPresented)
                if hasCoverActive {
                    if miniPlayer.isExpandedPresented {
                        miniPlayer.collapseFromExpanded()
                    }
                    if activePlayerConfig != nil {
                        activePlayerConfig = nil
                    }
                    swipePresentationTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 380_000_000)
                        guard !Task.isCancelled else { return }
                        if watchPartyRepo.pendingSwipeRoomPresentation?.id == next.id {
                            presentedSwipeRoom = next
                        }
                    }
                } else {
                    presentedSwipeRoom = next
                }
            }
            .fullScreenCover(item: $activePlayerConfig, onDismiss: {
                activePlayerConfig = nil
            }) { config in
                PlayerView(config: config)
                    .preferredColorScheme(.dark)
                    .environment(\.colorScheme, .dark)
            }
            .onReceive(watchPartyRepo.$activePartyPlayerConfig) { config in
                if let config {
                    let wasExpanded = miniPlayer.isExpandedPresented
                    if miniPlayer.activeViewModel != nil {
                        miniPlayer.close(preserveSharedServices: true)
                    }
                    watchPartyRepo.activePartyPlayerConfig = nil
                    if wasExpanded {
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 350_000_000)
                            activePlayerConfig = config
                        }
                    } else {
                        activePlayerConfig = config
                    }
                }
            }
            .onAppear {
                if authRepo.isAuthenticated {
                    messengerRepo.startConversationsPolling()
                }
            }
            .task {
                CloudSyncService.shared.syncAllData()
            }
            .task(id: authRepo.currentUser?.photoURL) {
                await loadAvatarImage()
            }
            .onChange(of: authRepo.isAuthenticated) { _, isAuth in
                if !isAuth {
                    miniPlayer.close(leaveWatchParty: true)
                    loadedAvatarImage = nil
                    messengerRepo.stopConversationsPolling()
                } else {
                    messengerRepo.startConversationsPolling()
                    Task {
                        await loadAvatarImage()
                    }
                }
            }
            .onChange(of: authRepo.currentUser?.id) { _, _ in
                snowfallMotion.reset()
                Task {
                    await loadAvatarImage()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("SlooshIntentPlayMovie"))) { notification in
                selectedTab = .home
            }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("SlooshIntentContinueWatching"))) { notification in
                selectedTab = .continueWatching
            }
            .onChange(of: deepLinkManager.targetMovieId) { _, newValue in
                if newValue != nil {
                    selectedTab = .home
                }
            }
            .onChange(of: deepLinkManager.targetClipId) { _, newValue in
                if MomentsFeature.isEnabled && newValue != nil {
                    selectedTab = .clips
                }
            }
            .onChange(of: deepLinkManager.targetTierId) { _, newValue in
                if newValue != nil {
                    selectedTab = .profile
                }
            }
            .onChange(of: deepLinkManager.targetChatPeer, initial: true) { _, newPeer in
                guard newPeer != nil else { return }
                if miniPlayer.isExpandedPresented {
                    miniPlayer.collapseFromExpanded()
                }
                if activePlayerConfig != nil {
                    activePlayerConfig = nil
                }
                selectedTab = .chatDestination
            }
            .onChange(of: deepLinkManager.targetChannel, initial: true) { _, newChannel in
                guard newChannel != nil else { return }
                if miniPlayer.isExpandedPresented {
                    miniPlayer.collapseFromExpanded()
                }
                if activePlayerConfig != nil {
                    activePlayerConfig = nil
                }
                selectedTab = .chatDestination
            }
        }
        .overlay {
            GeometryReader { fullProxy in
                FloatingMiniPlayerView(
                    manager: miniPlayer,
                    containerSize: fullProxy.size,
                    safeAreaInsets: contentSafeAreaInsets
                )
            }
            .ignoresSafeArea()
            .allowsHitTesting(miniPlayer.activeViewModel != nil && miniPlayer.isMiniVisible)
        }
    }

    // MARK: - Avatar Helpers

    private func renderCircularAvatar(
        from image: UIImage?,
        initials: String,
        isSelected: Bool,
        size: CGFloat = 28
    ) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)

        let rendered = renderer.image { ctx in
            let cgContext = ctx.cgContext
            let bounds = CGRect(x: 0, y: 0, width: size, height: size)
            let traits = UITraitCollection.current
            let accent = UIColor.slooshAccent.resolvedColor(with: traits)

            let strokeWidth: CGFloat = 2.0
            let circleRect = bounds.insetBy(dx: strokeWidth / 2.0, dy: strokeWidth / 2.0)

            if let img = image {
                cgContext.saveGState()
                let clipPath = UIBezierPath(ovalIn: circleRect)
                clipPath.addClip()

                let imgSize = img.size
                if imgSize.width > 0 && imgSize.height > 0 {
                    let scale = max(circleRect.width / imgSize.width, circleRect.height / imgSize.height)
                    let drawWidth = imgSize.width * scale
                    let drawHeight = imgSize.height * scale
                    let drawRect = CGRect(
                        x: circleRect.midX - drawWidth / 2.0,
                        y: circleRect.midY - drawHeight / 2.0,
                        width: drawWidth,
                        height: drawHeight
                    )
                    img.draw(in: drawRect, blendMode: .normal, alpha: isSelected ? 1.0 : 0.82)
                }
                cgContext.restoreGState()
            } else {
                let fallbackBg = isSelected
                    ? accent.withAlphaComponent(0.25)
                    : (traits.userInterfaceStyle == .dark ? UIColor(white: 0.2, alpha: 1.0) : UIColor(white: 0.85, alpha: 1.0))
                let textColor = isSelected
                    ? accent
                    : (traits.userInterfaceStyle == .dark ? UIColor.white : UIColor.black)

                fallbackBg.setFill()
                UIBezierPath(ovalIn: circleRect).fill()

                let cleanInitials = initials.trimmingCharacters(in: .whitespacesAndNewlines)
                let textToDraw = cleanInitials.isEmpty ? "S" : String(cleanInitials.prefix(1)).uppercased()

                let fontSize: CGFloat = max(10, circleRect.width * 0.48)
                let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)

                let paragraphStyle = NSMutableParagraphStyle()
                paragraphStyle.alignment = .center

                let attributes: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: textColor,
                    .paragraphStyle: paragraphStyle
                ]

                let textSize = (textToDraw as NSString).size(withAttributes: attributes)
                let textRect = CGRect(
                    x: circleRect.origin.x + (circleRect.width - textSize.width) / 2.0,
                    y: circleRect.origin.y + (circleRect.height - textSize.height) / 2.0,
                    width: textSize.width,
                    height: textSize.height
                )
                (textToDraw as NSString).draw(in: textRect, withAttributes: attributes)
            }

            // Stroke only when selected: accent green border. When unselected: clean borderless avatar.
            if isSelected {
                let strokePath = UIBezierPath(ovalIn: circleRect)
                strokePath.lineWidth = strokeWidth
                accent.setStroke()
                strokePath.stroke()
            }
        }

        return rendered.withRenderingMode(.alwaysOriginal)
    }

    private static func resolveInitialAvatar(for user: UserProfile?) -> UIImage? {
        guard let source = user?.photoURL, !source.isEmpty else { return nil }
        if let decoded = AvatarImageProcessor.decodeImage(from: source) {
            return decoded
        }
        if source.starts(with: "http"), let url = URL(string: source) {
            let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 5)
            if let cachedData = URLCache.shared.cachedResponse(for: request)?.data,
               let img = UIImage(data: cachedData) {
                ImageCache.shared.insertImage(img, forKey: source)
                return img
            }
        }
        return nil
    }

    @MainActor
    private func loadAvatarImage() async {
        guard authRepo.isAuthenticated, let user = authRepo.currentUser else {
            if loadedAvatarImage != nil {
                loadedAvatarImage = nil
                avatarVersion += 1
            }
            return
        }

        guard let source = user.photoURL, !source.isEmpty else {
            if loadedAvatarImage != nil {
                loadedAvatarImage = nil
                avatarVersion += 1
            }
            return
        }

        // 1. Base64 or cached image
        if let decoded = AvatarImageProcessor.decodeImage(from: source) {
            if loadedAvatarImage != decoded {
                loadedAvatarImage = decoded
                avatarVersion += 1
            }
            return
        }

        // 2. Remote HTTP/HTTPS URL
        if source.starts(with: "http"), let url = URL(string: source) {
            let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
            if let cachedResponse = URLCache.shared.cachedResponse(for: request),
               let cachedImg = UIImage(data: cachedResponse.data) {
                ImageCache.shared.insertImage(cachedImg, forKey: source)
                if loadedAvatarImage != cachedImg {
                    loadedAvatarImage = cachedImg
                    avatarVersion += 1
                }
                return
            }

            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode),
                   let downloadedImg = UIImage(data: data) {
                    URLCache.shared.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
                    ImageCache.shared.insertImage(downloadedImg, forKey: source)
                    loadedAvatarImage = downloadedImg
                    avatarVersion += 1
                }
            } catch {
                // Ignore network failure, fallback will remain visible
            }
        }
    }
}
