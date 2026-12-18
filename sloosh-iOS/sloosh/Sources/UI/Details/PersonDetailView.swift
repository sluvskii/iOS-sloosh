import SwiftUI

struct PersonDetailView: View {
    private let initialName: String?
    private let initialPhoto: String?
    private let navigationTransitionID: String?
    private let navigationTransitionNamespace: Namespace.ID?
    @StateObject private var model: PersonDetailViewModel
    @Namespace private var galleryNamespace
    @Namespace private var filmNamespace
    @State private var selected: PersonSection?
    @State private var selectedPhoto: String?
    @State private var gallery: GallerySelection?
    @State private var showsTitle = false
    @State private var tint = Color.black
    @State private var filters = PersonFilmFilters()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(personId: Int, initialName: String? = nil, initialPhoto: String? = nil,
         navigationTransitionID: String? = nil, navigationTransitionNamespace: Namespace.ID? = nil) {
        self.initialName = initialName
        self.initialPhoto = initialPhoto
        self.navigationTransitionID = navigationTransitionID
        self.navigationTransitionNamespace = navigationTransitionNamespace
        _model = StateObject(wrappedValue: PersonDetailViewModel(
            personId: personId, initialName: initialName, initialPhoto: initialPhoto
        ))
    }

    var body: some View {
        GeometryReader { geo in
            let inset = geo.safeAreaInsets.top
            let heroHeight = min(520, max(320, min(geo.size.width * 1.15, (geo.size.height + inset) * 0.58)))
            ScrollView {
                VStack(spacing: 0) {
                    if model.failed && model.profile == nil {
                        AppEmptyStateView.networkError(message: "Не удалось загрузить данные") {
                            Task { await model.loadDetails(force: true) }
                        }
                        .frame(minHeight: geo.size.height * 0.75)
                    } else {
                        PersonHero(name: model.profile?.name ?? initialName,
                                   alias: model.profile?.alias, role: model.profile?.role,
                                   photos: photos, index: photoIndex(in: photos),
                                   width: geo.size.width, height: heroHeight, inset: inset, tint: $tint,
                                   namespace: galleryNamespace, open: openPortrait)
                        if let profile = model.profile {
                            profileSections(profile)
                        } else {
                            PersonLoadingView()
                        }
                    }
                }
                .padding(.bottom, 32)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .onScrollGeometryChange(for: Bool.self) { scroll in
                scroll.contentOffset.y + scroll.contentInsets.top > heroHeight - inset - 48
            } action: { _, collapsed in
                showsTitle = collapsed
            }
            .refreshable { await model.loadDetails(force: true) }
        }
        .background(tint.ignoresSafeArea())
        .autoRetryOnReconnect(when: model.failed && model.profile == nil) {
            await model.loadDetails(force: true)
        }
        .optionalZoomNavigationTransition(sourceID: navigationTransitionID, in: navigationTransitionNamespace)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(model.profile?.name ?? initialName ?? "")
                    .font(.headline)
                    .lineLimit(1)
                    .opacity(showsTitle ? 1 : 0)
                    .accessibilityHidden(!showsTitle)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showsTitle)
            }
        }
        .fullScreenCover(item: $gallery) { selection in
            PersonPhotoGalleryView(photos: selection.photos, currentIndex: photoIndex(in: selection.photos))
                .navigationTransition(.zoom(sourceID: "portrait", in: galleryNamespace))
                .environment(\.colorScheme, .dark)
                .preferredColorScheme(.dark)
        }
        .task { await model.loadDetails() }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
    }

    private var photos: [String] {
        model.profile?.photos ?? PersonProfilePolicy.gallery(primary: initialPhoto, photos: [])
    }

    // Keep the same portrait across refreshes even if its position changes.
    private func photoIndex(in images: [String]) -> Binding<Int> {
        Binding(get: {
            selectedPhoto.flatMap { images.firstIndex(of: $0) } ?? 0
        }, set: { index in
            if images.indices.contains(index) { selectedPhoto = images[index] }
        })
    }

    private func openPortrait() {
        guard !photos.isEmpty else { return }
        gallery = GallerySelection(photos: photos)
    }

    private func profileSections(_ profile: PersonProfile) -> some View {
        let tabs = profile.sections
        let current = selected.flatMap { tabs.contains($0) ? $0 : nil } ?? tabs[0]
        return VStack(spacing: 16) {
            if tabs.count > 1 {
                Picker("Раздел", selection: Binding(get: { current }, set: { selected = $0 })) {
                    ForEach(tabs) { tab in Text(tab.rawValue).tag(tab) }
                }
                .pickerStyle(.segmented)
            }
            switch current {
            case .works:
                PersonFilmographySection(works: profile.works, filters: $filters, namespace: filmNamespace)
            case .about:
                PersonBioSection(profile: profile)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}

private struct GallerySelection: Identifiable {
    let photos: [String]
    let id = UUID()
}

private struct PersonLoadingView: View {
    var body: some View {
        VStack(spacing: 18) {
            PosterShimmerPlaceholder(cornerRadius: 16).frame(height: 32)
            HStack(spacing: 12) {
                ForEach(0..<3, id: \.self) { _ in
                    PosterShimmerPlaceholder(cornerRadius: 12).aspectRatio(2/3, contentMode: .fit)
                }
            }
        }
        .padding(16)
        .posterWaveGroup()
        .accessibilityLabel("Загрузка данных")
    }
}
