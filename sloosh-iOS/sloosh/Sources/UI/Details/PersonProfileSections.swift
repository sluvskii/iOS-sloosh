import SwiftUI

struct PersonBioSection: View {
    let profile: PersonProfile

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            let bio = profile.biography
            if profile.birthday != nil || profile.deathday != nil || profile.birthplace != nil {
                VStack(alignment: .leading, spacing: 14) {
                    fact("Дата рождения", profile.birthday)
                    fact("Место рождения", profile.birthplace)
                    fact("Дата смерти", profile.deathday)
                }
                Divider()
            }
            paragraph("Биография", bio.bio)
            paragraph("Главные награды", bio.awards)
            paragraph("Главные проекты", bio.projects)
            paragraph("Интересный факт", bio.fact)
        }
        .padding(.top, 8)
        .frame(maxWidth: 620, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
        .textSelection(.enabled)
    }

    @ViewBuilder private func fact(_ label: String, _ value: String?) -> some View {
        if let value {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.footnote).foregroundStyle(.secondary)
                Text(value).font(.body.weight(.medium))
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private func paragraph(_ title: String, _ text: String?) -> some View {
        if let text {
            VStack(alignment: .leading, spacing: 7) {
                Text(title).detailHeading()
                Text(text)
                    .font(.callout)
                    .lineSpacing(3)
                    .foregroundStyle(.white.opacity(0.82))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct PersonPhotoMenu: View {
    let photo: String
    let open: () -> Void

    var body: some View {
        Button("Открыть фото", systemImage: "arrow.up.left.and.arrow.down.right", action: open)
        Button("Сохранить в Фото", systemImage: "photo.badge.arrow.down") {
            Task { await PersonPhotoActions.savePhotoToLibrary(photo) }
        }
        Button("Поделиться", systemImage: "square.and.arrow.up") {
            PersonPhotoActions.sharePhotoUrl(photo)
        }
    }
}

struct PersonPhotoGrid: View {
    let photos: [String]
    let namespace: Namespace.ID
    let open: (Int) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), spacing: 10)], spacing: 10) {
            ForEach(Array(photos.enumerated()), id: \.element) { index, photo in
                Button { open(index) } label: {
                    Color.clear.aspectRatio(3.0 / 4.0, contentMode: .fit)
                        .overlay {
                            AsyncCachedImage(url: URL(string: photo), maxPixelSize: 960,
                                             revealStyle: .vignetteMaterialize(cornerRadius: 16)) {
                                PosterShimmerPlaceholder(cornerRadius: 16, seed: photo)
                            } content: { image in
                                GeometryReader { geo in
                                    Image(uiImage: image)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                                }
                            } fallback: {
                                Image(systemName: "photo").foregroundStyle(.secondary)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .contentShape(Rectangle())
                        .matchedTransitionSource(id: "photo-\(index)", in: namespace)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Фото \(index + 1) из \(photos.count)")
                .contextMenu { PersonPhotoMenu(photo: photo) { open(index) } }
            }
        }
    }
}
