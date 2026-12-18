import SwiftUI

struct PersonHero: View {
    let name: String?
    let alias: String?
    let role: String?
    let photos: [String]
    @Binding var index: Int
    let layout: PersonHeaderLayout
    let inset: CGFloat
    @State private var backdrop: UIImage?
    @Binding var tint: Color
    @Binding var showsTitle: Bool
    let namespace: Namespace.ID
    let open: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let pull = reduceMotion ? 0 : max(0, geo.frame(in: .named("personViewport")).minY)
                carousel(width: geo.size.width, height: layout.imageHeight + pull)
                    .modifier(BackdropFade())
                    .matchedTransitionSource(id: "portrait", in: namespace)
                    .offset(y: -inset - pull)
            }
            .frame(height: max(0, layout.captionTop - inset))

            caption
        }
    }

    private var caption: some View {
        VStack(spacing: 5) {
            if photos.count > 1 {
                let start = PersonProfilePolicy.indicatorStart(index: index, count: photos.count)
                BackdropPageIndicator(count: min(8, photos.count), selectedIndex: Binding(
                    get: { index - start }, set: { index = start + $0 }
                ), progress: 0)
                .padding(.bottom, 6)
                .accessibilityHidden(true)
            }
            if let name {
                Text(name)
                    .font(.largeTitle.bold())
                    .tracking(-0.65)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .onGeometryChange(for: Bool.self) { proxy in
                        proxy.frame(in: .named("personViewport")).midY < 0
                    } action: { collapsed in
                        showsTitle = collapsed
                    }
            } else {
                PosterShimmerPlaceholder(cornerRadius: 8).frame(width: 210, height: 34)
            }
            let subtitle = [role, alias].compactMap { $0 }.joined(separator: "  ·  ")
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.74))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 18)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }

    private func carousel(width w: CGFloat, height h: CGFloat) -> some View {
        Group {
            if photos.isEmpty {
                Image(systemName: "person.fill")
                    .font(.system(size: 86))
                    .foregroundStyle(.tertiary)
            } else {
                ZStack {
                    // A single backdrop stays in place while the sharp pages slide.
                    if let backdrop {
                        Image(uiImage: backdrop)
                            .resizable()
                            .scaledToFill()
                            .frame(width: w, height: h)
                            .clipped()
                            .blur(radius: 32, opaque: true)
                            .id(ObjectIdentifier(backdrop))
                            .transition(.opacity)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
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
                .clipped()
            }
        }
        .frame(width: w, height: h)
    }

    private func portrait(_ photo: String, width: CGFloat, height: CGFloat) -> some View {
        AsyncCachedImage(url: URL(string: photo), maxPixelSize: 2048) {
            PosterShimmerPlaceholder(cornerRadius: 0, seed: photo, surface: .backdrop)
        } content: { image in
            let bounds = CGSize(width: width, height: height)
            let fit = PersonHeaderLayout.fittedImage(image.size, in: bounds)
            let horizontal = PersonHeaderLayout.edgeFraction(imageLength: fit.width, viewportLength: width)
            Image(uiImage: image)
                .resizable()
                .frame(width: fit.width, height: fit.height)
                .mask { edgeMask(horizontal, horizontal: true) }
                .mask {
                    if fit.height < height - 0.5 {
                        edgeMask(PersonHeaderLayout.edgeFraction(imageLength: fit.height, viewportLength: height),
                                 horizontal: false)
                    } else {
                        Color.black
                    }
                }
                .frame(width: width, height: height)
                .task(id: photos.indices.contains(index) && photos[index] == photo) {
                    guard photos.indices.contains(index), photos[index] == photo else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                        backdrop = image
                    }
                    let average = await Task.detached(priority: .utility) { image.averageColor }.value
                    guard !Task.isCancelled, let average else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.35)) {
                        tint = Color(average.blended(with: .black, fraction: 0.35))
                    }
                }
        } fallback: {
            Image(systemName: "person.fill")
                .font(.system(size: 86))
                .foregroundStyle(.tertiary)
        }
        .frame(width: width, height: height)
    }

    private func edgeMask(_ fraction: CGFloat, horizontal: Bool) -> LinearGradient {
        // Sample smoothstep so the opacity flattens out at both ends of the blend.
        let ramp: [Gradient.Stop] = (0...8).map { step in
            let t = Double(step) / 8
            return Gradient.Stop(color: .black.opacity(t * t * (3 - 2 * t)), location: CGFloat(t) * fraction)
        }
        let mirrored = ramp.reversed().map { Gradient.Stop(color: $0.color, location: 1 - $0.location) }
        return LinearGradient(stops: ramp + mirrored,
                              startPoint: horizontal ? .leading : .top,
                              endPoint: horizontal ? .trailing : .bottom)
    }
}
