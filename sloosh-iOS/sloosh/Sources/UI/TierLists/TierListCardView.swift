import SwiftUI

/// Обложка тир-листа для сеток (профиль автора и подборки):
/// единая стабильная высота коллажа 142pt, скругления и нативные цвета.
struct TierListCardView: View {
    let title: String
    let subtitle: String?
    let posterUrls: [String]
    var badge: String?
    var likesCount: Int?

    static let coverHeight: CGFloat = 142

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            cover
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 6) {
                    if let badge {
                        Text(badge)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                    if let likes = likesCount, likes > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "heart.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("\(likes)")
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                        }
                        .foregroundStyle(.secondary)
                    }
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var cover: some View {
        let posters = Array(posterUrls.prefix(4))
        Group {
            if posters.count >= 3 {
                let columns = [GridItem(.flexible(), spacing: 2), GridItem(.flexible(), spacing: 2)]
                let cellHeight = (Self.coverHeight - 2) / 2
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(0..<4, id: \.self) { idx in
                        if idx < posters.count {
                            poster(posters[idx])
                                .frame(height: cellHeight)
                        } else {
                            Rectangle()
                                .fill(Color(UIColor.tertiarySystemFill))
                                .frame(height: cellHeight)
                        }
                    }
                }
            } else if posters.count == 2 {
                HStack(spacing: 2) {
                    poster(posters[0])
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    poster(posters[1])
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let first = posters.first {
                poster(first)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ZStack {
                    Color(UIColor.tertiarySystemFill)
                    Image(systemName: "list.star")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.coverHeight)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private func poster(_ urlString: String) -> some View {
        Color.clear
            .overlay {
                AsyncCachedImage(
                    url: URL(string: urlString),
                    maxPixelSize: 480,
                    revealStyle: .vignetteMaterialize(cornerRadius: 10),
                    placeholder: {
                        PosterShimmerPlaceholder(cornerRadius: 10, seed: urlString)
                    },
                    content: { image in
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    },
                    fallback: { Color(UIColor.tertiarySystemFill) }
                )
            }
            .clipped()
    }
}
