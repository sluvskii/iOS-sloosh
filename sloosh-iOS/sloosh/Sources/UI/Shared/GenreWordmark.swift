import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Local monochrome vector artwork. A successful asset is the title, not a
/// decoration beside a duplicate label. Missing assets retain the existing
/// film-logo typography; large accessibility sizes use readable system text.
struct GenreWordmark: View {
    let category: CatalogGenreDiscovery
    let width: CGFloat
    let height: CGFloat
    private let artwork: Image?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(category: CatalogGenreDiscovery, width: CGFloat, height: CGFloat, artwork: Image?) {
        self.category = category
        self.width = width
        self.height = height
        self.artwork = artwork
    }

    #if canImport(UIKit)
    init(category: CatalogGenreDiscovery, width: CGFloat, height: CGFloat) {
        // Check the actual bundled asset exists. The named SwiftUI Image
        // selects its luminosity variant from the view's own environment.
        let name = category.assetName
        let image = UIImage(named: name) == nil ? nil : Image(name)
        self.init(category: category, width: width, height: height, artwork: image)
    }
    #endif

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                Text(category.title)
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
                CatalogFallbackLogoTitle(title: category.title, isOverlay: false, centersInk: true)
            }
        }
        .frame(width: width, height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(category.title))
    }
}
