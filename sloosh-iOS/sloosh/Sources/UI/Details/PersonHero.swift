import SwiftUI

struct PersonHero: View {
    let name: String?
    let alias: String?
    let role: String?
    let photo: String?
    let width: CGFloat
    let height: CGFloat
    let inset: CGFloat
    @Binding var tint: Color
    let namespace: Namespace.ID
    let open: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var wide: Bool { width > height * 1.35 }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let role {
                Text(role)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.slooshAccent)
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
        .padding(.horizontal, 18)
        .padding(.bottom, 12)
        .padding(.trailing, wide ? height * 0.74 : 0)
        .frame(maxWidth: .infinity, minHeight: height - inset, alignment: .bottomLeading)
        .background {
            GeometryReader { geo in
                let pull = reduceMotion ? 0 : max(0, geo.frame(in: .global).minY - inset)
                let h = geo.size.height + inset + pull
                let w = geo.size.width
                Button(action: open) {
                    portrait(width: w, height: h)
                        .overlay {
                            LinearGradient(stops: [
                                .init(color: .black.opacity(0.18), location: 0),
                                .init(color: .clear, location: 0.28),
                                .init(color: .clear, location: 0.46),
                                .init(color: tint.opacity(0.76), location: 0.78),
                                .init(color: tint, location: 1)
                            ], startPoint: .top, endPoint: .bottom)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(photo == nil)
                .accessibilityLabel("Открыть портрет")
                .matchedTransitionSource(id: "portrait", in: namespace)
                .contextMenu { if let photo { PersonPhotoMenu(photo: photo, open: open) } }
                .offset(y: -inset - pull)
            }
        }
    }

    private func portrait(width: CGFloat, height: CGFloat) -> some View {
        AsyncCachedImage(url: photo.flatMap(URL.init(string:))) {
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
                .task(id: photo) {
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
