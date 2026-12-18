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
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        if model.failed && model.profile == nil {
                            AppEmptyStateView.networkError(message: "Не удалось загрузить данные") {
                                Task { await model.loadDetails(force: true) }
                            }
                            .frame(minHeight: geo.size.height * 0.75)
                        } else {
                            PersonHero(name: model.profile?.name ?? initialName,
                                       alias: model.profile?.alias, role: model.profile?.role,
                                       photo: model.profile?.portrait ?? initialPhoto,
                                       width: geo.size.width, height: heroHeight, inset: inset, tint: $tint,
                                       namespace: galleryNamespace, open: openPortrait)
                            if let profile = model.profile {
                                profileSections(profile, reader: reader)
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
            PersonGalleryPresentation(selection: selection)
                .navigationTransition(.zoom(sourceID: selection.source, in: galleryNamespace))
                .environment(\.colorScheme, .dark)
                .preferredColorScheme(.dark)
        }
        .task { await model.loadDetails() }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
    }

    private func openPortrait() {
        let photos = model.profile?.photos ?? PersonProfilePolicy.gallery(primary: initialPhoto, photos: [])
        guard !photos.isEmpty else { return }
        gallery = GallerySelection(photos: photos, index: 0, source: "portrait")
    }

    private func profileSections(_ profile: PersonProfile, reader: ScrollViewProxy) -> some View {
        let tabs = profile.sections
        let current = selected.flatMap { tabs.contains($0) ? $0 : nil } ?? tabs[0]
        return Section {
            Group {
                switch current {
                case .works:
                    PersonFilmographySection(works: profile.works, filters: $filters, namespace: filmNamespace)
                case .about:
                    PersonBioSection(profile: profile)
                case .photos:
                    PersonPhotoGrid(photos: profile.photos, namespace: galleryNamespace) { index in
                        gallery = GallerySelection(photos: profile.photos, index: index, source: "photo-\(index)")
                    }
                }
            }
            .padding(.horizontal, 16)
        } header: {
            if tabs.count > 1 {
                Picker("Раздел", selection: Binding(get: { current }, set: { next in
                    selected = next
                    if showsTitle { reader.scrollTo("person-tabs", anchor: .top) }
                })) {
                    ForEach(tabs) { tab in Text(tab.rawValue).tag(tab) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(tint)
                .id("person-tabs")
            }
        }
    }
}

// Freeze the gallery while open, even if a background refresh changes photo order.
private struct GallerySelection: Identifiable {
    let photos: [String]
    let index: Int
    let source: String
    var id: String { source }
}

private struct PersonGalleryPresentation: View {
    let selection: GallerySelection
    @State private var index: Int
    @Environment(\.dismiss) private var dismiss

    init(selection: GallerySelection) {
        self.selection = selection
        _index = State(initialValue: selection.index)
    }

    var body: some View {
        PersonPhotoGalleryView(photos: selection.photos, currentIndex: $index, onDismiss: { dismiss() })
    }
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
