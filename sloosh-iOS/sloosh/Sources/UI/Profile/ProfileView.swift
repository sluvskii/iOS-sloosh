import SwiftUI
import UIKit

typealias FavoriteCategory = MediaCollectionCategory

extension MediaCollectionCategory {
    static func genreTokens(for favorite: FavoriteDto) -> [String] {
        favorite.genres?.flatMap { [$0.id, $0.name].compactMap { $0 } } ?? []
    }

    func filterFavorites(_ items: [FavoriteDto]) -> [FavoriteDto] {
        filter(items, mediaType: \.type, title: \.title, genreTokens: Self.genreTokens(for:))
    }
}

struct ProfileView: View {
    @StateObject private var favoritesRepo = FavoritesRepository.shared
    @StateObject private var authRepo = AuthRepository.shared
    @State private var selectedCategory: FavoriteCategory = {
        UserContextMemory.load(forKey: UserContextMemory.profileCategoryKey)
            .flatMap(FavoriteCategory.init(rawValue:)) ?? .all
    }()
    @State private var requestedCategory: FavoriteCategory? = nil
    @State private var headerCategory: FavoriteCategory? = nil
    @State private var hasValidatedSavedCategory = false
    @State private var showsSettings = false
    @State private var showsDownloads = false
    @State private var showsTierLists = false
    @State private var deepLinkTierId: String?
    @State private var showAuthSheet = false
    @State private var showSignOutAlert = false
    @State private var showEditProfileSheet = false
    @State private var showAdminDashboard = false
    @State private var showMyProfile = false
    @Namespace private var navigationTransition
    @AppStorage("cardDensity") private var cardDensity: CardDensity = .regular
    @State private var directPlaybackMovie: MediaDto?
    @State private var pendingPlayerConfig: PlayerConfig?
    @State private var playerConfig: PlayerConfig?

    private enum ProfileSheetDestination: Identifiable {
        case editProfile
        case adminDashboard
        case directPlay(MediaDto)

        var id: String {
            switch self {
            case .editProfile: return "editProfile"
            case .adminDashboard: return "adminDashboard"
            case .directPlay(let movie): return "directPlay_\(movie.id)"
            }
        }
    }

    private enum ProfileCoverDestination: Identifiable {
        case auth
        case player(PlayerConfig)

        var id: String {
            switch self {
            case .auth: return "auth"
            case .player(let config): return "player_\(config.id)"
            }
        }
    }

    private var activeProfileSheet: Binding<ProfileSheetDestination?> {
        Binding(
            get: {
                if let movie = directPlaybackMovie { return .directPlay(movie) }
                if showAdminDashboard { return .adminDashboard }
                if showEditProfileSheet { return .editProfile }
                return nil
            },
            set: { newValue in
                switch newValue {
                case .editProfile:
                    showAdminDashboard = false
                    directPlaybackMovie = nil
                    showEditProfileSheet = true
                case .adminDashboard:
                    showEditProfileSheet = false
                    directPlaybackMovie = nil
                    showAdminDashboard = true
                case .directPlay(let movie):
                    showEditProfileSheet = false
                    showAdminDashboard = false
                    directPlaybackMovie = movie
                case .none:
                    showEditProfileSheet = false
                    showAdminDashboard = false
                    directPlaybackMovie = nil
                }
            }
        )
    }

    private var activeProfileCover: Binding<ProfileCoverDestination?> {
        Binding(
            get: {
                if let playerConfig { return .player(playerConfig) }
                if showAuthSheet { return .auth }
                return nil
            },
            set: { newValue in
                switch newValue {
                case .auth:
                    playerConfig = nil
                    showAuthSheet = true
                case .player(let config):
                    showAuthSheet = false
                    playerConfig = config
                case .none:
                    showAuthSheet = false
                    playerConfig = nil
                }
            }
        )
    }

    private var profileHeaderTitle: String {
        if authRepo.isAuthenticated {
            if let tag = authRepo.currentUser?.displayTag, !tag.isEmpty {
                return tag
            }
            return authRepo.currentUser?.displayTitle ?? "Профиль"
        }
        return "Профиль"
    }

    private var columns: [GridItem] {
        let spacing: CGFloat = cardDensity == .compact ? 8 : 16
        let minWidth: CGFloat = cardDensity == .compact ? 95 : 105
        return [GridItem(.adaptive(minimum: minWidth), spacing: spacing)]
    }

    private func favorites(for category: FavoriteCategory) -> [FavoriteDto] {
        category.filterFavorites(favoritesRepo.favorites)
    }

    var filteredFavorites: [FavoriteDto] {
        favorites(for: selectedCategory)
    }

    private var categoryCounts: [FavoriteCategory: Int] {
        MediaCollectionCategory.counts(
            for: favoritesRepo.favorites,
            mediaType: \.type,
            title: \.title,
            genreTokens: FavoriteCategory.genreTokens(for:)
        )
    }

    var body: some View {
        NavigationStack {
            ProfileCategoryContentView(
                selectedCategory: $selectedCategory,
                requestedCategory: $requestedCategory,
                headerCategory: $headerCategory,
                favoritesRepo: favoritesRepo,
                favorites: filteredFavorites,
                navigationTransition: navigationTransition,
                columns: columns,
                cardDensity: cardDensity,
                directPlaybackMovie: $directPlaybackMovie
            )
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    avatarHeaderButton
                        .tint(authRepo.isAuthenticated ? .primary : Color.slooshAccent)
                }

                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showsTierLists = true
                    } label: {
                        Image(systemName: "list.star")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.primary)
                            .glassForeground()
                    }
                    .tint(.primary)
                    .accessibilityLabel("Тир-листы")
                }

                ToolbarItem(placement: .principal) {
                    let displayedCategory = headerCategory ?? selectedCategory
                    ToolbarSectionMenu(
                        options: FavoriteCategory.allCases,
                        selection: selectedCategory,
                        displayedOption: displayedCategory,
                        counts: categoryCounts,
                        style: .titled(profileHeaderTitle),
                        accessibilityLabelText: "\(profileHeaderTitle), избранное: \(displayedCategory.title)"
                    ) { category in
                        requestedCategory = category
                    }
                }
                .sharedBackgroundVisibility(.hidden)

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showsDownloads = true
                    } label: {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.primary)
                            .glassForeground()
                    }
                    .tint(.primary)
                    .accessibilityLabel("Загрузки")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showsSettings = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.primary)
                            .glassForeground()
                    }
                    .tint(.primary)
                    .accessibilityLabel("Настройки")
                }
            }
            .navigationDestination(isPresented: $showsDownloads) {
                DownloadsView()
            }
            .navigationDestination(isPresented: $showsTierLists) {
                TierListsHomeView()
            }
            .navigationDestination(item: $deepLinkTierId) { tierId in
                TierListViewerView(listId: tierId, initialList: nil)
            }
            .onReceive(DeepLinkManager.shared.$targetTierId) { tierId in
                guard let tierId, !tierId.isEmpty else { return }
                deepLinkTierId = tierId
                DeepLinkManager.shared.clearTierTarget()
            }
            .navigationDestination(isPresented: $showsSettings) {
                SettingsView()
            }
            .navigationDestination(isPresented: $showMyProfile) {
                if let user = authRepo.currentUser {
                    let displayName = (user.displayName?.isEmpty == false ? user.displayName! : nil) ?? user.displayTitle
                    let slooshUser = SlooshUser(
                        id: user.id,
                        displayName: displayName,
                        tag: user.tag,
                        avatarUrl: user.photoURL
                    )
                    UserProfileDetailView(user: slooshUser, chatContext: false)
                }
            }
            .alert(
                "Выйти из аккаунта?",
                isPresented: $showSignOutAlert
            ) {
                Button("Выйти", role: .destructive) {
                    authRepo.signOut()
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Вы действительно хотите выйти из своего аккаунта?")
            }
            .sheet(item: activeProfileSheet, onDismiss: {
                if let pending = pendingPlayerConfig {
                    pendingPlayerConfig = nil
                    DispatchQueue.main.async {
                        playerConfig = pending
                    }
                }
            }) { sheet in
                switch sheet {
                case .editProfile:
                    EditProfileSheet()
                case .adminDashboard:
                    AdminDashboardView()
                case .directPlay(let movie):
                    HomeDirectPlayWrapper(
                        movieId: movie.id,
                        fallbackTitle: movie.title ?? movie.name ?? movie.originalTitle ?? "",
                        initialKpId: movie.externalIds?.kp
                    ) { config in
                        pendingPlayerConfig = config
                        directPlaybackMovie = nil
                    }
                }
            }
            .fullScreenCover(item: activeProfileCover, onDismiss: {
                playerConfig = nil
            }) { cover in
                switch cover {
                case .auth:
                    AuthView()
                case .player(let config):
                    PlayerView(config: config)
                        .preferredColorScheme(.dark)
                        .environment(\.colorScheme, .dark)
                }
            }
            .onChange(of: selectedCategory) { _, newValue in
                UserContextMemory.save(newValue.rawValue, forKey: UserContextMemory.profileCategoryKey)
            }
            .onChange(of: favoritesRepo.favorites.count) { _, total in
                guard !hasValidatedSavedCategory, total > 0 else { return }
                hasValidatedSavedCategory = true
                let resolved = UserContextMemory.resolveNonEmptyCategory(
                    saved: selectedCategory,
                    fallback: .all,
                    countInSaved: categoryCounts[selectedCategory] ?? 0,
                    totalCount: total
                )
                if resolved != selectedCategory {
                    headerCategory = nil
                    selectedCategory = resolved
                }
            }
            .autoRetryOnReconnect(when: favoritesRepo.favorites.isEmpty) {
                await CloudSyncService.shared.syncAllDataAsync()
            }
            .onAppear {
                if !hasValidatedSavedCategory, !favoritesRepo.favorites.isEmpty {
                    hasValidatedSavedCategory = true
                    let resolved = UserContextMemory.resolveNonEmptyCategory(
                        saved: selectedCategory,
                        fallback: .all,
                        countInSaved: categoryCounts[selectedCategory] ?? 0,
                        totalCount: favoritesRepo.favorites.count
                    )
                    if resolved != selectedCategory {
                        headerCategory = nil
                        selectedCategory = resolved
                    }
                }
                Task {
                    await CloudSyncService.shared.syncAllDataAsync()
                }
            }
        }
    }

    // MARK: - Avatar Header Menu

    @ViewBuilder
    private var avatarHeaderButton: some View {
        if authRepo.isAuthenticated {
            Menu {
                if authRepo.isAdmin {
                    Button {
                        showAdminDashboard = true
                    } label: {
                        Label("Панель управления", systemImage: "shield.fill")
                    }
                }

                Button {
                    showMyProfile = true
                } label: {
                    Label("Мой профиль", systemImage: "person.crop.circle")
                }

                Button {
                    showEditProfileSheet = true
                } label: {
                    Label("Редактировать профиль", systemImage: "pencil")
                }

                Button {
                    Task {
                        await CloudSyncService.shared.syncAllDataAsync(force: true)
                        favoritesRepo.reloadFromDb()
                    }
                } label: {
                    Label("Синхронизировать", systemImage: "arrow.triangle.2.circlepath")
                }

                Divider()

                Button(role: .destructive) {
                    showSignOutAlert = true
                } label: {
                    Label {
                        Text("Выйти из аккаунта")
                    } icon: {
                        if let img = UIImage(systemName: "rectangle.portrait.and.arrow.right")?.withTintColor(.systemRed, renderingMode: .alwaysOriginal) {
                            Image(uiImage: img)
                        } else {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                        }
                    }
                }
                .tint(.red)
            } label: {
                ProfileAvatarButton(user: authRepo.currentUser)
            }
            .menuOrder(.priority)
        } else {
            Button {
                showAuthSheet = true
            } label: {
                ProfileAvatarButton(user: nil)
            }
        }
    }
}

/// Avatar button in Profile Header
private struct ProfileAvatarButton: View {
    let user: UserProfile?

    private var isAuthenticated: Bool {
        guard let user else { return false }
        return !user.isAnonymous
    }

    var body: some View {
        if isAuthenticated {
            SlooshAvatarView(userProfile: user, size: 30)
                .clipShape(Circle())
                .contentShape(Circle())
        } else {
            signInButton
        }
    }

    private var signInButton: some View {
        Text("Войти")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Color.slooshAccent)
    }
}

struct ProfileCategoryContentView: View {
    @Binding var selectedCategory: FavoriteCategory
    @Binding var requestedCategory: FavoriteCategory?
    @Binding var headerCategory: FavoriteCategory?
    @ObservedObject var favoritesRepo: FavoritesRepository
    let favorites: [FavoriteDto]
    let navigationTransition: Namespace.ID
    let columns: [GridItem]
    let cardDensity: CardDensity
    @Binding var directPlaybackMovie: MediaDto?

    @State private var metrics = HorizontalGalleryMetricsBox<FavoriteCategory>()
    @State private var viewportWidth: CGFloat = HorizontalGalleryScrollMetrics.portraitScreenWidth
    @State private var viewportHeight: CGFloat = max(320, HorizontalGalleryScrollMetrics.portraitScreenHeight - 190)

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                Color.clear.frame(height: 0).id("profile-scroll-top")

                ProfileGalleryStageView(
                    selectedCategory: $selectedCategory,
                    requestedCategory: $requestedCategory,
                    headerCategory: $headerCategory,
                    favoritesRepo: favoritesRepo,
                    activeFavorites: favorites,
                    navigationTransition: navigationTransition,
                    columns: columns,
                    cardDensity: cardDensity,
                    pageWidth: viewportWidth,
                    emptyStateHeight: max(280, viewportHeight - 24),
                    metrics: metrics,
                    swipe: metrics.swipe,
                    scrollProxy: scrollProxy,
                    directPlaybackMovie: $directPlaybackMovie
                )
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
            .onScrollGeometryChange(for: HorizontalGalleryScrollMetrics.self) { geometry in
                HorizontalGalleryScrollMetrics.from(geometry)
            } action: { _, newMetrics in
                guard metrics.apply(newMetrics) else { return }
                if abs(viewportWidth - newMetrics.width) > 1 {
                    viewportWidth = newMetrics.width
                }
                if abs(viewportHeight - newMetrics.viewportHeight) > 1 {
                    viewportHeight = newMetrics.viewportHeight
                }
            }
            .scrollIndicators(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .refreshable {
                await CloudSyncService.shared.syncAllDataAsync(force: true)
                favoritesRepo.reloadFromDb()
            }
        }
    }
}

private struct ProfileGalleryStageView: View {
    @Binding var selectedCategory: FavoriteCategory
    @Binding var requestedCategory: FavoriteCategory?
    @Binding var headerCategory: FavoriteCategory?
    @ObservedObject var favoritesRepo: FavoritesRepository
    let activeFavorites: [FavoriteDto]
    let navigationTransition: Namespace.ID
    let columns: [GridItem]
    let cardDensity: CardDensity
    let pageWidth: CGFloat
    let emptyStateHeight: CGFloat
    let metrics: HorizontalGalleryMetricsBox<FavoriteCategory>
    @ObservedObject var swipe: HorizontalGallerySwipeController<FavoriteCategory>
    let scrollProxy: ScrollViewProxy
    @Binding var directPlaybackMovie: MediaDto?

    var body: some View {
        let all = FavoriteCategory.allCases
        let activeCategory = selectedCategory
        let pageWidth = max(1, self.pageWidth)
        let fullPageHeight = max(HorizontalGalleryScrollMetrics.portraitScreenHeight, metrics.fullHeight)
        let stepStride = pageWidth + HorizontalGallerySwipeController<FavoriteCategory>.pageGap
        let offset = swipe.effectiveOffset(current: activeCategory, in: all, pageWidth: pageWidth)

        ZStack(alignment: .topLeading) {
            ForEach(swipe.visibleCategories(current: activeCategory, in: all), id: \.self) { cat in
                let isActive = cat == activeCategory
                let catFavorites = isActive ? activeFavorites : cat.filterFavorites(favoritesRepo.favorites)
                let hasContent = !favoritesRepo.favorites.isEmpty && !catFavorites.isEmpty
                let rawSavedY = isActive ? 0 : (metrics.savedScrollOffsets[cat] ?? 0)
                let savedY = hasContent ? rawSavedY : 0
                let topBleed = metrics.topBleed(isActive: isActive, savedY: savedY, extraTopMargin: 10)
                let xPos = isActive ? offset : (offset + (swipe.slideDirection > 0 ? stepStride : -stepStride))
                let yPos = isActive ? 0 : (metrics.topOffset - topBleed)
                let clipHeight: CGFloat? = isActive ? nil : (fullPageHeight + topBleed)

                EquatableView(
                    content: ProfileFavoritePageView(
                        category: cat,
                        hasAnyFavorites: !favoritesRepo.favorites.isEmpty,
                        favorites: catFavorites,
                        columns: columns,
                        cardDensity: cardDensity,
                        emptyStateHeight: emptyStateHeight,
                        navigationTransition: navigationTransition,
                        onDirectPlay: { media in
                            directPlaybackMovie = media
                        },
                        onDeleteFavorite: { favorite in
                            if let mediaId = favorite.mediaId, let type = favorite.type {
                                favoritesRepo.removeFromFavorites(mediaId: mediaId, mediaType: type)
                            }
                        },
                        onResetCategory: {
                            requestedCategory = .all
                        }
                    )
                )
                .offset(y: isActive ? 0 : -(savedY - topBleed))
                .frame(width: pageWidth, height: clipHeight, alignment: .top)
                .clipped()
                .allowsHitTesting(isActive)
                .offset(x: xPos, y: yPos)
            }
        }
        .background(
            HorizontalGallerySwipeAttachment(
                onBegan: { translationX in
                    swipe.handlePanBegan(
                        translationX,
                        metrics: metrics,
                        current: selectedCategory,
                        in: all,
                        pageWidth: pageWidth,
                        onPreviewCandidate: { candidate, _ in
                            if let candidate {
                                if headerCategory != candidate {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                        headerCategory = candidate
                                    }
                                }
                            } else if headerCategory != nil {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    headerCategory = nil
                                }
                            }
                        },
                        isStillCurrent: { target in
                            selectedCategory == target
                        },
                        onCommitState: { target in
                            headerCategory = nil
                            selectedCategory = target
                        }
                    )
                },
                onChanged: { translationX in
                    swipe.handlePanChanged(
                        translationX,
                        metrics: metrics,
                        current: selectedCategory,
                        in: all,
                        pageWidth: pageWidth,
                        onPreviewCandidate: { candidate, _ in
                            if let candidate {
                                if headerCategory != candidate {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                        headerCategory = candidate
                                    }
                                }
                            } else if headerCategory != nil {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    headerCategory = nil
                                }
                            }
                        },
                        isStillCurrent: { target in
                            selectedCategory == target
                        },
                        onCommitState: { target in
                            headerCategory = nil
                            selectedCategory = target
                        }
                    )
                },
                onEnded: { translationX, velocityX, didFinish in
                    swipe.handlePanEnded(
                        translationX,
                        velocityX: velocityX,
                        didFinish: didFinish,
                        metrics: metrics,
                        current: selectedCategory,
                        in: all,
                        pageWidth: pageWidth,
                        onPrepareCommitHeader: { target in
                            if headerCategory != target {
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                                    headerCategory = target
                                }
                            }
                        },
                        onPrepareCancelHeader: {
                            if headerCategory != nil {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    headerCategory = nil
                                }
                            }
                        },
                        isStillCurrent: { target in
                            selectedCategory == target
                        },
                        onCommitState: { target in
                            headerCategory = nil
                            selectedCategory = target
                        }
                    )
                },
                onScrollViewFound: { sv in
                    if swipe.attachedScrollView !== sv {
                        swipe.attachedScrollView = sv
                    }
                },
                onWindowDismiss: {
                    if swipe.dragOffset != 0 || swipe.slideDirection != 0 {
                        swipe.resetImmediately {
                            headerCategory = nil
                        }
                    }
                }
            )
        )
        .onChange(of: requestedCategory) { _, target in
            guard let target else { return }
            requestedCategory = nil
            swipe.handleRequestedCategoryChange(
                to: target,
                metrics: metrics,
                current: selectedCategory,
                in: all,
                scrollToTop: {
                    withAnimation(.easeOut(duration: 0.22)) {
                        scrollProxy.scrollTo("profile-scroll-top", anchor: .top)
                    }
                },
                onPrepareCommitHeader: { next in
                    if headerCategory != next {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                            headerCategory = next
                        }
                    }
                },
                isStillCurrent: { next in
                    selectedCategory == next
                },
                onCommitState: { next in
                    headerCategory = nil
                    selectedCategory = next
                }
            )
        }
    }
}

private struct ProfileFavoritePageView: View, Equatable {
    let category: FavoriteCategory
    let hasAnyFavorites: Bool
    let favorites: [FavoriteDto]
    let columns: [GridItem]
    let cardDensity: CardDensity
    let emptyStateHeight: CGFloat
    let navigationTransition: Namespace.ID
    let onDirectPlay: (MediaDto) -> Void
    let onDeleteFavorite: (FavoriteDto) -> Void
    let onResetCategory: () -> Void

    private let itemIds: [String]

    init(
        category: FavoriteCategory,
        hasAnyFavorites: Bool,
        favorites: [FavoriteDto],
        columns: [GridItem],
        cardDensity: CardDensity,
        emptyStateHeight: CGFloat,
        navigationTransition: Namespace.ID,
        onDirectPlay: @escaping (MediaDto) -> Void,
        onDeleteFavorite: @escaping (FavoriteDto) -> Void,
        onResetCategory: @escaping () -> Void
    ) {
        self.category = category
        self.hasAnyFavorites = hasAnyFavorites
        self.favorites = favorites
        self.columns = columns
        self.cardDensity = cardDensity
        self.emptyStateHeight = emptyStateHeight
        self.navigationTransition = navigationTransition
        self.onDirectPlay = onDirectPlay
        self.onDeleteFavorite = onDeleteFavorite
        self.onResetCategory = onResetCategory
        self.itemIds = favorites.map(\.artworkIdentifier)
    }

    static func == (lhs: ProfileFavoritePageView, rhs: ProfileFavoritePageView) -> Bool {
        lhs.category == rhs.category &&
        lhs.hasAnyFavorites == rhs.hasAnyFavorites &&
        lhs.cardDensity == rhs.cardDensity &&
        lhs.emptyStateHeight == rhs.emptyStateHeight &&
        lhs.itemIds == rhs.itemIds
    }

    var body: some View {
        Group {
            if !hasAnyFavorites {
                ProfileEmptyState(
                    icon: "heart.slash",
                    title: "Пока ничего не добавлено",
                    message: "Сохраняйте фильмы и сериалы в избранное, чтобы быстро возвращаться к ним позже."
                )
                .frame(height: emptyStateHeight)
            } else if favorites.isEmpty {
                AppEmptyStateView(
                    icon: category.menuIcon,
                    title: "В разделе «\(category.menuTitle)» пусто",
                    description: "Избранное из этой категории появится здесь.",
                    action: .init(label: "Показать все", style: .glass) {
                        onResetCategory()
                    }
                )
                .frame(height: emptyStateHeight)
            } else {
                let spacing: CGFloat = cardDensity == .compact ? 8 : 16
                let padding: CGFloat = cardDensity == .compact ? 12 : 16
                LazyVGrid(columns: columns, spacing: spacing) {
                    ForEach(favorites, id: \.artworkIdentifier) { favorite in
                        let media = favorite.toMediaDto()
                        MovieDetailsNavigationLink(movie: media, navigationTransition: navigationTransition, refreshArtwork: true)
                            .contextMenu {
                                Group {
                                    Button {
                                        onDirectPlay(media)
                                    } label: {
                                        Label("Смотреть", systemImage: "play.fill")
                                    }

                                    NavigationLink(destination: DetailsView(movieId: media.id, mediaType: media.type, navigationTransitionID: nil, navigationTransitionNamespace: nil)) {
                                        Label("Подробнее", systemImage: "info.circle")
                                    }

                                    Button(role: .destructive) {
                                        onDeleteFavorite(favorite)
                                    } label: {
                                        Label("Удалить", systemImage: "trash")
                                    }
                                }
                                .tint(nil)
                            }
                    }
                }
                .padding(.horizontal, padding)
            }
        }
    }
}

private struct ProfileEmptyState: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        AppEmptyStateView(
            icon: icon,
            title: title,
            description: message
        )
    }
}
