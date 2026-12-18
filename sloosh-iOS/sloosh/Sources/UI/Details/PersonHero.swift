import SwiftUI

struct PersonHero: View {
    let name: String?
    let alias: String?
    let role: String?
    let photos: [String]
    @Binding var index: Int
    let width: CGFloat
    let height: CGFloat
    let inset: CGFloat
    @Binding var tint: Color
    let namespace: Namespace.ID
    let open: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var wide: Bool { width > height * 1.35 }

    var body: some View {
        VStack(alignment: wide ? .leading : .center, spacing: 5) {
            if photos.count > 1 {
                let start = PersonProfilePolicy.indicatorStart(index: index, count: photos.count)
                BackdropPageIndicator(count: min(8, photos.count), selectedIndex: Binding(
                    get: { index - start }, set: { index = start + $0 }
                ), progress: 0)
                .padding(.bottom, 6)
                .accessibilityHidden(true)
            }
            if let role {
                Text(role)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.76))
            }
            if let name {
                Text(name)
                    .font(.largeTitle.bold())
                    .tracking(-0.65)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            } else {
                PosterShimmerPlaceholder(cornerRadius: 8).frame(width: 210, height: 34)
            }
            if let alias {
                Text(alias)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.72))
            }
        }
        .multilineTextAlignment(wide ? .leading : .center)
        .padding(.horizontal, 18)
        .padding(.bottom, 12)
        .padding(.trailing, wide ? height * 0.74 : 0)
        .frame(maxWidth: .infinity, minHeight: height - inset, alignment: wide ? .bottomLeading : .bottom)
        .background {
            GeometryReader { geo in
                let pull = reduceMotion ? 0 : max(0, geo.frame(in: .global).minY - inset)
                let h = geo.size.height + inset + pull
                let w = geo.size.width
                Group {
                    if photos.isEmpty {
                        Image(systemName: "person.fill")
                            .font(.system(size: 86))
                            .foregroundStyle(.tertiary)
                    } else {
                        TabView(selection: $index) {
                            ForEach(Array(photos.enumerated()), id: \.element) { position, photo in
                                Button(action: open) {
                                    portrait(photo, width: w, height: h)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Открыть фото \(position + 1) из \(photos.count)")
                                .contextMenu { PersonPhotoMenu(photo: photo, open: open) }
                                .tag(position)
                            }
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))
                    }
                }
                .frame(width: w, height: h)
                .overlay {
                    LinearGradient(stops: [
                        .init(color: .black.opacity(0.18), location: 0),
                        .init(color: .clear, location: 0.26),
                        .init(color: .clear, location: 0.42),
                        .init(color: tint.opacity(0.82), location: 0.77),
                        .init(color: tint, location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
                }
                .matchedTransitionSource(id: "portrait", in: namespace)
                .offset(y: -inset - pull)
            }
        }
    }

    private func portrait(_ photo: String, width: CGFloat, height: CGFloat) -> some View {
        AsyncCachedImage(url: URL(string: photo), maxPixelSize: 2048) {
            PosterShimmerPlaceholder(cornerRadius: 0, seed: photo, surface: .backdrop)
        } content: { image in
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: wide ? height * 0.88 : width, height: height, alignment: .top)
                .clipped()
                .mask {
                    if wide {
                        LinearGradient(colors: [.clear, .black, .black, .black], startPoint: .leading, endPoint: .trailing)
                    } else {
                        Color.black
                    }
                }
                .frame(width: width, height: height, alignment: .trailing)
                .task(id: photos.indices.contains(index) && photos[index] == photo) {
                    guard photos.indices.contains(index), photos[index] == photo else { return }
                    // Reuse the decoded portrait instead of requesting a second thumbnail.
                    let average = await Task.detached(priority: .utility) { image.averageColor }.value
                    guard !Task.isCancelled, let average else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.35)) {
                        tint = Color(average.blended(with: .black, fraction: 0.16))
                    }
                }
        } fallback: {
            Image(systemName: "person.fill")
                .font(.system(size: 86))
                .foregroundStyle(.tertiary)
        }
        .frame(width: width, height: height)
        .background(tint)
    }
}
