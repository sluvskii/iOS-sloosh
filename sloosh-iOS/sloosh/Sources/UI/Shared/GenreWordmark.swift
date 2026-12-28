import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Local monochrome vector artwork. A successful asset is the title, not a
/// decoration beside a duplicate label. Missing assets retain the existing
/// film-logo typography; large accessibility sizes use readable system text.
struct GenreWordmark: View {
    let title: String
    let width: CGFloat
    let height: CGFloat
    private let artwork: Image?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(title: String, width: CGFloat, height: CGFloat, artwork: Image?) {
        self.title = title
        self.width = width
        self.height = height
        self.artwork = artwork
    }

    init(category: CatalogGenreDiscovery, width: CGFloat, height: CGFloat, artwork: Image?) {
        self.init(title: category.title, width: width, height: height, artwork: artwork)
    }

    #if canImport(UIKit)
    init(title: String, category: CatalogGenreDiscovery?, width: CGFloat, height: CGFloat) {
        // Check the actual bundled asset exists. The named SwiftUI Image
        // selects its luminosity variant from the view's own environment.
        // Combined/unknown labels have no single approved asset, so they use
        // the complete title fallback instead of a misleading neighboring logo.
        let image: Image? = category.flatMap { category in
            let name = category.assetName
            return UIImage(named: name) == nil ? nil : Image(name)
        }
        self.init(title: title, width: width, height: height, artwork: image)
    }

    init(category: CatalogGenreDiscovery, width: CGFloat, height: CGFloat) {
        self.init(title: category.title, category: category, width: width, height: height)
    }
    #endif

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
            } else if let artwork {
                artwork
                    .resizable()
                    .renderingMode(.original)
                    .scaledToFit()
            } else {
                CatalogFallbackLogoTitle(title: title, isOverlay: false, centersInk: true)
            }
        }
        .frame(width: width, height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
    }
}
