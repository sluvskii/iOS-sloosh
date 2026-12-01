import SwiftUI
import UIKit

typealias FavoriteCategory = MediaCollectionCategory

extension MediaCollectionCategory {
    func filterFavorites(_ items: [FavoriteDto]) -> [FavoriteDto] {
        filter(items, mediaType: \.type, title: \.title)
    }
}

struct ProfileView: View {
    @StateObject private var favoritesRepo = FavoritesRepository.shared
    @StateObject private var authRepo = AuthRepository.shared
    @State private var selectedCategory: FavoriteCategory = .all
    @State private var requestedCategory: FavoriteCategory? = nil
    @State private var headerCategory: FavoriteCategory? = nil
    @State private var showsSettings = false
    @State private var showsDownloads = false
    @State private var showsTierLists = false
    @State private var deepLinkTierId: String?
    @State private var showAuthSheet = false
    @State private var showSignOutAlert = false
    @State private var showEditProfileSheet = false
    @State private var showAdminDashboard = false
    @State private var showMyProfile = false
    @AppStorage("cardDensity") private var cardDensity: CardDensity = .regular
    @State private var directPlaybackMovie: MediaDto?
    @State private var pendingPlayerConfig: PlayerConfig?
    @State private var playerConfig: PlayerConfig?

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

    private var categoryCounts: [FavoriteCategory: Int] {
        MediaCollectionCategory.counts(for: favoritesRepo.favorites, mediaType: \.type, title: \.title)
    }

    var body: some View {
        NavigationStack {
            ProfileCategoryContentView(
                selectedCategory: $selectedCategory,
                requestedCategory: $requestedCategory,
                headerCategory: $headerCategory,
                favoritesRepo: favoritesRepo,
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
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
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
                        let generator = UIImpactFeedbackGenerator(style: .medium)
                        generator.prepare()
                        generator.impactOccurred()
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
                        let generator = UIImpactFeedbackGenerator(style: .medium)
                        generator.prepare()
                        generator.impactOccurred()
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
            .fullScreenCover(isPresented: $showAuthSheet) {
                AuthView()
            }
            .sheet(isPresented: $showEditProfileSheet) {
                EditProfileSheet()
            }
            .sheet(isPresented: $showAdminDashboard) {
                AdminDashboardView()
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
            .sheet(item: $directPlaybackMovie, onDismiss: {
                if let pending = pendingPlayerConfig {
                    pendingPlayerConfig = nil
                    DispatchQueue.main.async {
                        playerConfig = pending
                    }
                }
            }) { movie in
                HomeDirectPlayWrapper(
                    movieId: movie.id,
                    fallbackTitle: movie.title ?? movie.name ?? movie.originalTitle ?? "",
                    initialKpId: movie.externalIds?.kp
                ) { config in
                    pendingPlayerConfig = config
                    directPlaybackMovie = nil
                }
            }
            .fullScreenCover(item: $playerConfig, onDismiss: {
                playerConfig = nil
            }) { config in
                PlayerView(config: config)
                    .preferredColorScheme(.dark)
                    .environment(\.colorScheme, .dark)
            }
            .onAppear {
                Task {
                    await CloudSyncService.shared.syncAllDataAsync()
                    favoritesRepo.reloadFromDb()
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
                        await CloudSyncService.shared.syncAllDataAsync()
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
    let columns: [GridItem]
    let cardDensity: CardDensity
    @Binding var directPlaybackMovie: MediaDto?

    var body: some View {
        NativeGalleryPager(
            categories: FavoriteCategory.allCases,
            selection: $selectedCategory,
            requestedCategory: $requestedCategory,
            headerCategory: $headerCategory
        ) { category, isActive, topRequest in
            ProfileGalleryScrollPage(
                category: category,
                isActive: isActive,
                topRequest: topRequest,
                favoritesRepo: favoritesRepo,
                columns: columns,
                cardDensity: cardDensity,
                directPlaybackMovie: $directPlaybackMovie
            )
        }
    }
}

private struct ProfileGalleryScrollPage: View {
    let category: FavoriteCategory
    let isActive: Bool
    let topRequest: Int
    @ObservedObject var favoritesRepo: FavoritesRepository
    @Namespace private var navigationTransition
    let columns: [GridItem]
    let cardDensity: CardDensity
    @Binding var directPlaybackMovie: MediaDto?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var topClearance: CGFloat = 0

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 0).id("profile-scroll-top")
                        .background(NativeGalleryScrollOwner(isActive: isActive, topClearance: $topClearance))
                    ProfileFavoritePageView(
                        category: category,
                        hasAnyFavorites: !favoritesRepo.favorites.isEmpty,
                        favorites: category.filterFavorites(favoritesRepo.favorites),
                        columns: columns,
                        cardDensity: cardDensity,
                        navigationTransition: navigationTransition,
                        onDirectPlay: { directPlaybackMovie = $0 },
                        onDeleteFavorite: { favorite in
                            if let mediaId = favorite.mediaId, let type = favorite.type {
                                favoritesRepo.removeFromFavorites(mediaId: mediaId, mediaType: type)
                            }
                        }
                    )
                    .padding(.top, topClearance + 8)
                    .padding(.bottom, 16)
                }
            }
            .scrollIndicators(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .galleryTopScrollEdge()
            .refreshable {
                await CloudSyncService.shared.syncAllDataAsync(force: true)
                favoritesRepo.reloadFromDb()
            }
            .onChange(of: topRequest) { _, _ in
                withAnimation(isActive && !reduceMotion ? .easeOut(duration: 0.24) : nil) {
                    proxy.scrollTo("profile-scroll-top", anchor: .top)
                }
            }
        }
    }
}

private struct ProfileFavoritePageView: View, Equatable {
    let category: FavoriteCategory
    let hasAnyFavorites: Bool
    let favorites: [FavoriteDto]
    let columns: [GridItem]
    let cardDensity: CardDensity
    let navigationTransition: Namespace.ID
    let onDirectPlay: (MediaDto) -> Void
    let onDeleteFavorite: (FavoriteDto) -> Void

    private let itemIds: [String]

    init(
        category: FavoriteCategory,
        hasAnyFavorites: Bool,
        favorites: [FavoriteDto],
        columns: [GridItem],
        cardDensity: CardDensity,
        navigationTransition: Namespace.ID,
        onDirectPlay: @escaping (MediaDto) -> Void,
        onDeleteFavorite: @escaping (FavoriteDto) -> Void
    ) {
        self.category = category
        self.hasAnyFavorites = hasAnyFavorites
        self.favorites = favorites
        self.columns = columns
        self.cardDensity = cardDensity
        self.navigationTransition = navigationTransition
        self.onDirectPlay = onDirectPlay
        self.onDeleteFavorite = onDeleteFavorite
        self.itemIds = favorites.map(\.artworkIdentifier)
    }

    static func == (lhs: ProfileFavoritePageView, rhs: ProfileFavoritePageView) -> Bool {
        lhs.category == rhs.category &&
        lhs.hasAnyFavorites == rhs.hasAnyFavorites &&
        lhs.cardDensity == rhs.cardDensity &&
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
                .padding(.top, 72)
                .padding(.bottom, 48)
            } else if favorites.isEmpty {
                ProfileEmptyState(
                    icon: "film.stack",
                    title: "В этой подборке пока пусто",
                    message: "Попробуйте выбрать другую категорию или добавьте что-нибудь в избранное."
                )
                .padding(.top, 72)
                .padding(.bottom, 48)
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
        .sensoryFeedback(.selection, trigger: category)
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
