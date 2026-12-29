import Foundation
import CoreGraphics
import CoreText
import SwiftUI

// UI-only dependency; production search state/DTOs/policies are compiled below.
struct PlayerConfig: Identifiable { let id = UUID() }

@main
struct CatalogSearchTests {
    @MainActor
    static func main() async throws {
        var count = 0
        func check(_ value: Bool, _ message: String) { precondition(value, message); count += 1 }
        func waitUntil(_ condition: () -> Bool) async {
            for _ in 0..<10_000 {
                if condition() { return }
                await Task.yield()
            }
            preconditionFailure("Search test did not reach the expected state")
        }
        check(StudioBrand.all.count == 31 && Set(StudioBrand.all.map(\.id)).count == 31, "All 31 canonical brands are distinct")
        check(StudioBrand.find(by: "sony")?.id == "sony-pictures" && StudioBrand.find(by: "amazon")?.id == "prime-video" && StudioBrand.find(by: "apple-tv")?.id == "apple-tv-plus", "Legacy route aliases resolve exactly")
        check(StudioBrand.find(by: "HBO Max")?.id == "hbo-max" && StudioBrand.find(by: "Disney+")?.id == "disney-plus" && StudioBrand.find(by: "Paramount+")?.id == "paramount-plus", "Streaming brands are not collapsed into studios")
        check(StudioBrand.find(by: "DC Studios") == nil && StudioBrand.find(by: "Disney Television Animation") == nil, "No substring alias matching")
        let unknownCompany = StudioBrand.fromTMDB(id: 56, name: "Other", isNetwork: false, logo: nil)
        let knownNetwork = StudioBrand.fromTMDB(id: 56, name: "Cartoon Network", isNetwork: true, logo: nil)
        check(unknownCompany.id == "company:56" && knownNetwork.id == "cartoon-network", "Company and network IDs have separate namespaces")
        check(StudioBrand.fromTMDB(id: 123456, name: "Unknown", isNetwork: true, logo: nil).id == "network:123456", "Unregistered network uses typed collection")
        check(knownNetwork.logoURL?.path == "/api/v1/brand-logos/network/56", "Lazy logo endpoint uses exact TMDB identity")
        check(StudioBrand.trustedLogoURL("https://untrusted.invalid/api/v1/brand-logos/network/56") == nil &&
              StudioBrand.trustedLogoURL("http://api.sloosh.workers.dev/api/v1/brand-logos/network/56") == nil, "Reject foreign and insecure logo URLs")
        let categories = try JSONDecoder().decode([CategorySectionDto].self, from: Data("""
        [{"section":"Networks","items":[{"id":"amazon","name":"Prime Video","type":"tv"},{"id":"new-tv","name":"New","type":"tv","tmdbId":123456,"logo":"https://api.sloosh.workers.dev/api/v1/brand-logos/network/123456"}]}]
        """.utf8))
        let serverBrands = StudioBrand.fromCategories(categories)
        check(serverBrands.map(\.id) == ["prime-video", "network:123456"], "Server list remains authoritative and preserves legacy compatibility")
        check(serverBrands.last?.logoURL?.path == "/api/v1/brand-logos/network/123456", "Server supplied logo URL resolves")
        let brandSections = [
            CategorySectionDto(section: "Studios", items: [
                CategoryItemDto(id: "marvel", name: "Marvel Studios", type: "movie", tmdbId: 420),
                CategoryItemDto(id: "shared", name: "Other company", type: "movie", tmdbId: 56),
                CategoryItemDto(id: "wrong-kind", name: "Wrong kind", type: "tv", tmdbId: 56),
                CategoryItemDto(id: "legacy", name: "Unknown legacy studio")
            ]),
            CategorySectionDto(section: "Networks", items: [
                CategoryItemDto(id: "amazon", name: "Prime Video"),
                CategoryItemDto(id: "shared", name: "Cartoon Network", type: "tv", tmdbId: 56)
            ]),
            CategorySectionDto(section: "Collections", items: [
                CategoryItemDto(id: "some-franchise", name: "Film series", type: "movie", tmdbId: 420),
                CategoryItemDto(id: "legacy", name: "Unrelated franchise")
            ])
        ]
        let railBrands = StudioBrand.fromCategories(brandSections)
        check(railBrands.filter { !$0.isNetwork }.map(\.id) == ["marvel", "company:56", "legacy"],
              "Studio rail uses production-company categories, never franchise TMDB IDs or wrong-kind metadata")
        check(railBrands.filter(\.isNetwork).map(\.id) == ["prime-video", "cartoon-network"],
              "Network rail keeps legacy aliases and same-number company/network identities independent")
        let collectionLogos = StudioBrand.logosByCollectionID(brandSections)
        check(collectionLogos["amazon"]?.id == "prime-video" && collectionLogos["marvel"]?.id == "marvel",
              "Tier picker shows typed brand art without changing its persisted collection ID")
        check(collectionLogos["shared"] == nil && collectionLogos["legacy"] == nil && collectionLogos["some-franchise"] == nil && collectionLogos["wrong-kind"] == nil,
              "Ambiguous collection IDs, generic collections and mismatched types never acquire a guessed studio logo")
        let detailLinks = StudioBrandReference.detailLinks(
            companies: [.init(id: 420, name: "Marvel Studios"), .init(id: 56, name: "Independent Company"), .init(id: 420, name: "Marvel duplicate")],
            networks: [.init(id: 56, name: "Cartoon Network")],
            fallback: StudioBrand.find(by: "pixar")
        )
        check(detailLinks.map(\.id) == ["marvel", "company:56", "cartoon-network"],
              "Details expose one navigation link per typed brand and never append a speculative fallback")
        check(detailLinks.first?.title == "Marvel Studios" && detailLinks.first?.brand.name == "Marvel",
              "Visual text fallback and accessibility retain the attribution name without changing canonical routes")
        check(detailLinks.map { $0.brand.logoURL(for: .dark)?.path } == ["/api/v1/brand-logos/company/420", "/api/v1/brand-logos/company/56", "/api/v1/brand-logos/network/56"],
              "Detail logo requests use the same typed resolver as the catalog toolbar")
        let brandFallback = StudioBrand.find(by: "netflix")
        let fallbackLinks = StudioBrandReference.detailLinks(companies: [], networks: [], fallback: brandFallback)
        check(fallbackLinks.count == 1 && fallbackLinks.first?.brand == brandFallback && fallbackLinks.first?.title == brandFallback?.name,
              "A detail reached through its brand collection retains a linked wordmark if the details omit attribution")
        check(StudioBrandReference.detailLinks(companies: [], networks: [], fallback: nil).isEmpty,
              "Details without identity do not invent brand links")
        let relatedBrand = RelatedStudioResponse(label: "Independent", tmdbId: 56, type: "movie").brand
        check(relatedBrand?.id == "company:56" && relatedBrand?.logoURL(for: .light)?.path == "/api/v1/brand-logos/company/56",
              "Related-releases chip has the same typed logo resolver")
        check(StudioBrand.all.allSatisfy { brand in
            brand.logoURL(for: .light)?.query == "appearance=light&v=3" &&
            brand.logoURL(for: .dark)?.query == "appearance=dark&v=3"
        }, "All established brand cache keys remain the working 2834 version in both appearances")
        let darkLogo = knownNetwork.logoURL(for: .dark)
        let lightLogo = knownNetwork.logoURL(for: .light)
        check(darkLogo?.path == "/api/v1/brand-logos/network/56" && darkLogo?.query == "appearance=dark&v=3", "Dark toolbar logo is versioned by appearance")
        check(lightLogo?.query == "appearance=light&v=3" && darkLogo != lightLogo, "Light and dark image cache identities differ")
        let themedCategory = StudioBrand(id: "test", name: "Test", slug: "test", isNetwork: false, tmdbId: 7,
                                         logo: "https://api.sloosh.workers.dev/api/v1/brand-logos/company/7?appearance=light&v=1")
        check(themedCategory.logoURL(for: .dark)?.query == "appearance=dark&v=3", "Replace stale appearance and version query items")
        for companyID in [4, 127928, 521] {
            let path = "/api/v1/brand-logos/company/\(companyID)"
            let cachedBrand = StudioBrand.fromTMDB(id: companyID, name: "Studio", isNetwork: false,
                                                   logo: "https://api.sloosh.workers.dev\(path)?appearance=dark&v=2")
            let fallbackBrand = StudioBrand.fromTMDB(id: companyID, name: "Studio", isNetwork: false, logo: nil)
            for brand in [cachedBrand, fallbackBrand] {
                check(brand.logoURL(for: .dark)?.path == path && brand.logoURL(for: .dark)?.query == "appearance=dark&v=3",
                      "Updated studio uses a new dark image cache identity")
                check(brand.logoURL(for: .light)?.path == path && brand.logoURL(for: .light)?.query == "appearance=light&v=3",
                      "Updated studio uses a new light image cache identity")
            }
        }
        let legacyArtwork = "https://api.sloosh.workers.dev/api/v1/images/tmdb/w500/logo.png"
        let legacyBrand = StudioBrand(id: "legacy", name: "Legacy", slug: "legacy", isNetwork: false, logo: legacyArtwork)
        check(legacyBrand.logoURL(for: .dark)?.absoluteString == legacyArtwork, "Direct artwork does not receive brand endpoint parameters")
        let foreignBrand = StudioBrand(id: "bad", name: "Bad", slug: "bad", isNetwork: false, logo: "https://bad.invalid/api/v1/brand-logos/company/7")
        check(foreignBrand.logoURL(for: .dark) == nil, "Theme helper does not bypass gateway trust")
        check(StudioLogoContrast.classify(premultipliedRGBA: [0,0,0,0, 0,0,0,255, 20,20,20,100]) == .dark, "Dark monochrome mark is classified with alpha")
        check(StudioLogoContrast.classify(premultipliedRGBA: [0,0,0,0, 255,255,255,255]) == .light, "Transparent padding ignored")
        check(StudioLogoContrast.classify(premultipliedRGBA: [0,0,0,255, 255,255,255,255]) == .mixed, "Mixed polarity logo never templated")
        check(StudioLogoContrast.classify(premultipliedRGBA: [0,0,0,255, 248,0,0,255]) == .mixed, "Colored logo never templated")
        check(StudioLogoContrast.classify(premultipliedRGBA: [255,255,255,255, 255,255,255,255]) == .mixed, "Opaque flat logo cannot become a template rectangle")
        check(StudioLogoContrast.classify(premultipliedRGBA: [0,0,0,0, 0,85,165,255]) == .mixed,
              "Blue studio wordmark must preserve original brand colors")
        check(StudioLogoContrast.detailInk(premultipliedRGBA: [0,0,0,0, 0,0,0,255, 0,0,0,128]) == .dark,
              "Alpha-backed black Columbia/Pascal marks require baked detail contrast")
        check(StudioLogoContrast.detailInk(premultipliedRGBA: [0,0,0,0, 35,35,35,255, 90,90,90,255, 148,150,149,255]) == .dark,
              "Shaded neutral TSG art is dark ink, rather than a colored mark")
        check(StudioLogoContrast.detailInk(premultipliedRGBA: [0,0,0,0, 0,85,165,255, 30,30,30,255]) == .mixed,
              "Actual dark brand colors remain unmodified")
        check(StudioLogoContrast.detailInk(premultipliedRGBA: [0,0,0,0, 0,0,0,255, 255,255,255,255]) == .mixed,
              "Mixed light/dark artwork must not be flattened")
        check(StudioLogoContrast.detailInk(premultipliedRGBA: [0,0,0,255, 0,0,0,255]) == .mixed,
              "An opaque dark plate must not become a solid white rectangle")
        check(StudioLogoContrast.detailInk(premultipliedRGBA: [0,0,0,0, 0,0,0,4]) == nil
              && StudioLogoContrast.detailInk(premultipliedRGBA: []) == nil,
              "A decoded transparent or empty asset falls back to the attribution name")
        check(StudioLogoContrast.detailInk(premultipliedRGBA: [0,0,0,0, 240,240,240,255]) == .light,
              "White monochrome artwork supports contrast on a light appearance")

        // Test production CGImage processing, not just its classifier. Use
        // real premultiplied images similar to the user-visible TMDB marks.
        func rasterFixture(_ colors: [(UInt8, UInt8, UInt8)], opaquePlate: Bool = false) -> CGImage {
            let width = 16
            var data = [UInt8](repeating: 0, count: width * width * 4)
            let area = opaquePlate ? 0..<width : 3..<13
            for y in area {
                for x in area {
                    let i = (y * width + x) * 4
                    let band = min(colors.count - 1, (x - area.lowerBound) * colors.count / area.count)
                    let rgb = colors[band]
                    data[i] = rgb.0; data[i+1] = rgb.1; data[i+2] = rgb.2; data[i+3] = 255
                }
            }
            return StudioLogoRaster.makeImage(data, width: width, height: width)!
        }
        func rasterPixels(_ image: CGImage) -> [UInt8] {
            StudioLogoRaster.pixels(image, width: image.width, height: image.height)!
        }
        func opaqueColorCount(_ data: [UInt8], _ r: UInt8, _ g: UInt8, _ b: UInt8) -> Int {
            stride(from: 0, to: data.count, by: 4).filter {
                data[$0+3] == 255 && data[$0] == r && data[$0+1] == g && data[$0+2] == b
            }.count
        }
        let blackLogo = rasterFixture([(0,0,0)])
        let whiteOnDark = StudioLogoRaster.prepare(blackLogo, darkBackground: true)!
        check(whiteOnDark.treatment == .neutralTint &&
              opaqueColorCount(rasterPixels(whiteOnDark.image), 255,255,255) == 100 &&
              opaqueColorCount(rasterPixels(whiteOnDark.image), 0,0,0) == 0,
              "Black TMDB wordmark renders actual opaque white pixels, rather than a SwiftUI template")
        check(rasterPixels(whiteOnDark.image)[3] == 0 && whiteOnDark.image.width == blackLogo.width,
              "Baked contrast preserves the transparent canvas and dimensions")
        let whiteLogo = rasterFixture([(255,255,255)])
        let blackOnLight = StudioLogoRaster.prepare(whiteLogo, darkBackground: false)!
        check(blackOnLight.treatment == .neutralTint && opaqueColorCount(rasterPixels(blackOnLight.image), 0,0,0) == 100,
              "Light appearance bakes actual black pixels")
        let brightLogo = rasterFixture([(229,9,20)])
        let brightRendered = StudioLogoRaster.prepare(brightLogo, darkBackground: true)!
        check(brightRendered.treatment == .original && rasterPixels(brightRendered.image) == rasterPixels(brightLogo),
              "A recognizable red logo remains its exact colors")
        let mixedDark = rasterFixture([(0,0,0),(0,0,0),(0,0,0),(0,40,90)])
        let originalDarkPixels = rasterPixels(mixedDark)
        let contrasted = StudioLogoRaster.prepare(mixedDark, darkBackground: true)!
        let contrastedPixels = rasterPixels(contrasted.image)
        check(contrasted.treatment == .neutralAccentTint &&
              contrasted.image.width == mixedDark.width && contrasted.image.height == mixedDark.height &&
              opaqueColorCount(contrastedPixels, 255,255,255) == opaqueColorCount(originalDarkPixels, 0,0,0) &&
              opaqueColorCount(contrastedPixels, 0,40,90) == opaqueColorCount(originalDarkPixels, 0,40,90),
              "Mixed logo (Sony/Peacock/HBO Max) adapts only dominant neutral letters; colored accent pixels stay exact")
        check(stride(from: 3, to: contrastedPixels.count, by: 4).allSatisfy {
            contrastedPixels[$0] == originalDarkPixels[$0]
        }, "Mixed-logo adaptation does not add a contour, backdrop or change alpha")

        // The real Sony source is a colored striped emblem (including neutral
        // black/gray stripes) separated by a transparent gap from the letters.
        // Simulate that measured geometry; compare every decoded emblem byte.
        func sonyFixture(whiteText: Bool, bridged: Bool = false) -> CGImage {
            let width = 120
            let height = 18
            var data = [UInt8](repeating: 0, count: width * height * 4)
            let stripeColors: [(UInt8, UInt8, UInt8)] = [(0,0,0), (210,20,30), (45,45,45), (20,100,200), (240,240,240)]
            for y in 1..<17 {
                for x in 0..<16 {
                    let i = (y * width + x) * 4
                    let rgb = stripeColors[x % stripeColors.count]
                    data[i] = rgb.0; data[i+1] = rgb.1; data[i+2] = rgb.2; data[i+3] = 255
                }
            }
            for y in 4..<14 {
                for x in 18..<119 where x % 9 != 0 || x == 18 {
                    let i = (y * width + x) * 4
                    let value: UInt8 = whiteText ? 255 : 0
                    data[i] = value; data[i+1] = value; data[i+2] = value; data[i+3] = 255
                }
            }
            // Partial-alpha gray edge belongs to the emblem too.
            data[15 * 4] = 20; data[15 * 4 + 1] = 20
            data[15 * 4 + 2] = 20; data[15 * 4 + 3] = 80
            if bridged {
                for x in 16..<24 { data[(8 * width + x) * 4 + 3] = 255 }
            }
            return StudioLogoRaster.makeImage(data, width: width, height: height)!
        }
        let sonyBrand = StudioBrand.find(by: "sony-pictures")!
        let sonyProtection = StudioLogoRaster.Protection.forBrand(sonyBrand)
        check(sonyProtection == .sonyEmblem &&
              StudioLogoRaster.Protection.forBrand(.fromTMDB(id: 34, name: "Other network", isNetwork: true, logo: nil)) == .none &&
              StudioLogoRaster.Protection.forBrand(StudioBrand.find(by: "netflix")!) == .none,
              "Only the typed Sony Pictures company receives emblem protection, never other studios or same-ID networks")
        func sonyEmblemEqual(_ original: [UInt8], _ adapted: [UInt8]) -> Bool {
            for y in 0..<18 {
                let i = y * 120 * 4
                if original[i..<(i + 18 * 4)] != adapted[i..<(i + 18 * 4)] { return false }
            }
            return true
        }
        let sonyBlack = sonyFixture(whiteText: false)
        let sonyOriginal = rasterPixels(sonyBlack)
        let sonyDark = StudioLogoRaster.prepare(sonyBlack, darkBackground: true, protection: sonyProtection)!
        let sonyDarkPixels = rasterPixels(sonyDark.image)
        check(sonyDark.treatment == .neutralAccentTint &&
              sonyEmblemEqual(sonyOriginal, sonyDarkPixels) &&
              sonyDarkPixels[(8 * 120 + 20) * 4] == 255,
              "Only Sony's black text turns white; every emblem RGB/alpha byte is identical")
        check(stride(from: 3, to: sonyOriginal.count, by: 4).allSatisfy {
            sonyOriginal[$0] == sonyDarkPixels[$0]
        }, "Sony keeps the entire source alpha mask")
        let sonyLight = StudioLogoRaster.prepare(sonyBlack, darkBackground: false, protection: sonyProtection)!
        check(sonyLight.treatment == .original && rasterPixels(sonyLight.image) == sonyOriginal,
              "On light glass the original black Sony text and emblem are untouched")
        let sonyWhite = sonyFixture(whiteText: true)
        let sonyWhiteOriginal = rasterPixels(sonyWhite)
        let sonyWhiteLight = StudioLogoRaster.prepare(sonyWhite, darkBackground: false, protection: sonyProtection)!
        let sonyWhiteLightPixels = rasterPixels(sonyWhiteLight.image)
        check(sonyWhiteLight.treatment == .neutralAccentTint &&
              sonyEmblemEqual(sonyWhiteOriginal, sonyWhiteLightPixels) &&
              sonyWhiteLightPixels[(8 * 120 + 20) * 4] == 0,
              "If white Sony text is supplied, light contrast still preserves the exact emblem")
        let sonyUnknown = sonyFixture(whiteText: true, bridged: true)
        let sonyUnknownResult = StudioLogoRaster.prepare(sonyUnknown, darkBackground: true, protection: sonyProtection)!
        check(sonyUnknownResult.treatment == .original && rasterPixels(sonyUnknownResult.image) == rasterPixels(sonyUnknown),
              "An unrecognized but discernible Sony layout is not automatically recolored")
        check(StudioLogoRaster.prepare(blackLogo, darkBackground: true, protection: sonyProtection) == nil,
              "If unknown Sony artwork cannot be safely recolored and is invisible, use the normal title fallback")

        check(StudioLogoRaster.prepare(mixedDark, darkBackground: false)?.treatment == .original,
              "The same dark colored wordmark is already legible on a light appearance")
        let mixedLight = rasterFixture([(255,255,255),(255,255,255),(255,255,255),(220,0,40)])
        let lightAdapted = StudioLogoRaster.prepare(mixedLight, darkBackground: false)!
        check(lightAdapted.treatment == .neutralAccentTint &&
              opaqueColorCount(rasterPixels(lightAdapted.image), 0,0,0) == opaqueColorCount(rasterPixels(mixedLight), 255,255,255) &&
              opaqueColorCount(rasterPixels(lightAdapted.image), 220,0,40) == opaqueColorCount(rasterPixels(mixedLight), 220,0,40),
              "Light appearance changes a dominant white neutral layer without changing the colorful accent")
        let genuinelyColored = rasterFixture([(30,82,91)])
        let preserved = StudioLogoRaster.prepare(genuinelyColored, darkBackground: true)!
        check(preserved.treatment == .original && rasterPixels(preserved.image) == rasterPixels(genuinelyColored),
              "A discernible dark saturated wordmark retains its brand color; the search caption improves readability")
        let unrescuableColor = rasterFixture([(12,24,46)])
        check(StudioLogoRaster.prepare(unrescuableColor, darkBackground: true) == nil,
              "A saturated mark with almost no contrast uses its readable name instead of a hollow outline")
        check(!StudioLogoRaster.hasDominantNeutralLayer([0,0,0,255, 0,0,0,255, 0,0,0,255, 255,255,255,255, 240,0,0,255],
                                                      darkBackground: true),
              "Significant opposite neutral ink prevents recoloring mixed-polarity shapes")
        func repeatedRGBA(_ rgba: [UInt8], count: Int) -> [UInt8] {
            Array(repeating: rgba, count: count).flatMap { $0 }
        }
        let measuredHBOStyle = repeatedRGBA([0,0,0,255], count: 11)
            + repeatedRGBA([100,20,160,255], count: 9)
        let noDominantNeutral = repeatedRGBA([0,0,0,255], count: 10)
            + repeatedRGBA([0,40,90,255], count: 10)
        let darkLetteringPlusBrightAccent = repeatedRGBA([0,0,0,255], count: 8)
            + repeatedRGBA([0,200,255,255], count: 12)
        let minorNeutralDecoration = repeatedRGBA([0,0,0,255], count: 2)
            + repeatedRGBA([0,200,255,255], count: 18)
        check(StudioLogoRaster.hasDominantNeutralLayer(measuredHBOStyle, darkBackground: true)
              && !StudioLogoRaster.hasDominantNeutralLayer(noDominantNeutral, darkBackground: true),
              "Real mixed black lettering can occupy 55% of visible ink; most low-contrast ink must be neutral")
        check(StudioLogoRaster.hasDominantNeutralLayer(darkLetteringPlusBrightAccent, darkBackground: true)
              && !StudioLogoRaster.hasDominantNeutralLayer(minorNeutralDecoration, darkBackground: true),
              "Adapt a substantial unreadable neutral wordmark beside bright color without recoloring minor decorative elements")
        let transparentLogo = StudioLogoRaster.makeImage([UInt8](repeating: 0, count: 16*16*4), width: 16, height: 16)!
        check(StudioLogoRaster.prepare(transparentLogo, darkBackground: true) == nil,
              "A fully decoded but transparent asset asks the view for its text fallback")
        check(StudioLogoRaster.prepare(rasterFixture([(0,0,0)], opaquePlate: true), darkBackground: true) == nil,
              "Do not draw a giant opaque contrast plate when the source has no visible mark")

        // Exercise the same existing Sloosh font and real UI slot in all
        // loader phases. The iOS-specific loading wave is the same modifier as
        // RemoteLogoView; test the underlying visible wordmark without Metal.
        let fontPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("sloosh/Resources/Fonts/\(CatalogFallbackTitleStyle.fontFileName)")
        var fontError: Unmanaged<CFError>?
        check(CTFontManagerRegisterFontsForURL(fontPath as CFURL, .process, &fontError),
              "The actual bundled catalog wordmark font is installed for render tests")
        let brandFont = CTFontCreateWithName(CatalogFallbackTitleStyle.postScriptName as CFString, 20, nil)
        check(CTFontCopyPostScriptName(brandFont) as String == CatalogFallbackTitleStyle.postScriptName,
              "Studio fallback is rendered with the same actual film title font")
        func tileRaster<Artwork: View>(_ artwork: Artwork, phase: StudioBrandLogoPhase, dark: Bool) -> (CGImage, [UInt8]) {
            let view = StudioBrandLogoPresentation(title: "Columbia Pictures", phase: phase, maxWidth: 128, height: 48) {
                artwork
            }
            .frame(width: 128, height: 48)
            .frame(width: 140, height: 58)
            .environment(\.colorScheme, dark ? .dark : .light)
            .background(dark ? Color.black : Color.white)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            guard let image = renderer.cgImage else { fatalError("Studio title-or-logo slot did not render") }
            return (image, rasterPixels(image))
        }
        func brightInk(_ pixels: [UInt8]) -> Int {
            stride(from: 0, to: pixels.count, by: 4).filter {
                pixels[$0] > 180 && pixels[$0+1] > 180 && pixels[$0+2] > 180
            }.count
        }
        func redInk(_ pixels: [UInt8]) -> Int {
            stride(from: 0, to: pixels.count, by: 4).filter {
                pixels[$0] > 180 && pixels[$0+1] < 110 && pixels[$0+2] < 110
            }.count
        }
        let loadingDarkTile = tileRaster(Color.red, phase: .loading, dark: true)
        let missingDarkTile = tileRaster(Color.red, phase: .unavailable, dark: true)
        let invalidDarkTile = tileRaster(Color.clear, phase: .unavailable, dark: true)
        let loadedDarkTile = tileRaster(Color.red, phase: .loaded, dark: true)
        check(brightInk(loadingDarkTile.1) > 15 && brightInk(missingDarkTile.1) > 15
              && redInk(loadingDarkTile.1) == 0 && redInk(missingDarkTile.1) == 0,
              "Loading and unavailable phases show the actual readable fallback wordmark, not the artwork")
        check(invalidDarkTile.1 == missingDarkTile.1,
              "A decoded-but-unusable image renders exactly the same wordmark as a failed or missing image")
        check(redInk(loadedDarkTile.1) > 100 && brightInk(loadedDarkTile.1) == 0,
              "Successful artwork replaces the name entirely; no duplicate caption survives")
        check(loadedDarkTile.0.width == 140 && loadedDarkTile.0.height == 58 &&
              [loadingDarkTile, missingDarkTile, invalidDarkTile].allSatisfy {
                  $0.0.width == loadedDarkTile.0.width && $0.0.height == loadedDarkTile.0.height
              }, "All real SwiftUI brand loader phases share the stable 140 x 58 pt genre hit envelope")
        let missingLightTile = tileRaster(Color.clear, phase: .unavailable, dark: false)
        check(stride(from: 0, to: missingLightTile.1.count, by: 4).filter {
            missingLightTile.1[$0] < 75 && missingLightTile.1[$0+1] < 75 && missingLightTile.1[$0+2] < 75
        }.count > 15, "The same actual fallback wordmark is dark and readable in a light appearance")

        let suite = "sloosh.search.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let film = MediaDto(originalId: .string("42"), title: "Ёлки", year: .int(2026), rating: 7.5,
                            type: "movie", genres: [GenreDto(id: "35", name: "Comedy")], countries: ["RU"])
        let series = MediaDto(originalId: .string("42"), title: "Сериал", originalTitle: "Series", year: .int(2025),
                              rating: 8, type: "tv", genres: [GenreDto(id: "18", name: "Drama")], countries: ["US"])
        let anime = MediaDto(originalId: .string("movie_2"), title: "Аниме", type: "movie",
                             genres: [GenreDto(id: "16", name: nil)], countries: ["JP"])
        check(CatalogSearchQuery.text("  Ёлки\n \t2026 ") == "Ёлки 2026", "Normalize repeated whitespace, preserve readable query")
        check(CatalogSearchQuery.key("ЁЛКИ—2026!") == CatalogSearchQuery.key("елки 2026"), "Case, punctuation and ё/е comparison")
        check(CatalogSearchQuery.key("первый") != CatalogSearchQuery.key("первыи"), "Cyrillic й must remain distinct from и")
        check(CatalogSearchQuery.text(String(repeating: "я", count: 10_000)).count == 200, "Bound untrusted query length")
        check(CatalogSearchQuery.alternatives("ghbdtn").contains("привет"), "Recover Russian text typed on Latin keyboard")
        check(CatalogSearchQuery.alternatives("руддщ").contains("hello"), "Recover Latin text typed on Russian keyboard")
        check(!CatalogSearchQuery.alternatives("первый").contains(where: { $0.contains("pervy") }), "Russian queries never rewrite into Latin transliteration")
        check(CatalogSearchQuery.alternatives("я").isEmpty && CatalogSearchQuery.alternatives("film фильм").isEmpty, "Do not transform short or mixed-script titles blindly")
        check(CatalogSearchQuery.alternatives("matrix").count <= 2, "Fallback budget is bounded")
        check(CatalogSearchQuery.editDistance("матрица", "матирца") == 1, "Adjacent transposition counts as one typo")
        check(CatalogSearchQuery.suggestions(for: "матирца", candidates: ["Матрица", "Совсем другое"]) == ["Матрица"], "Typo-aware suggestions from observed titles")
        check(CatalogSearchQuery.suggestions(for: "ел", candidates: ["Ёлки", "ЁЛКИ", "Елена"]) == ["Ёлки", "Елена"], "Suggestions deduplicate normalized titles, retain stable order")
        check(CatalogSearchPolicy.merge([], [film], order: nil).count == 1, "Posterless releases remain searchable")
        check(CatalogSearchPolicy.merge([], [MediaDto(originalId: .string("7"), originalTitle: "Only original")], order: nil).count == 1, "Original-title-only records remain searchable")
        check(CatalogSearchPolicy.merge([], [MediaDto(originalId: .string("7"), title: " \n")], order: nil).isEmpty, "Malformed untitled records are rejected")
        check(CatalogSearchPolicy.merge([film], [series, film, series], order: nil).count == 2, "Same-number film and series survive typed deduplication, including duplicates within one page")
        check(CatalogSearchPolicy.matches(film, filters: SearchFilters(type: "FILM", ratingFrom: 7.5, ratingTo: 7.5, yearFrom: 2026, yearTo: 2026, genres: "комедия", countries: "Россия")), "Inclusive bounds and RU/EN/numeric metadata aliases")
        check(!CatalogSearchPolicy.matches(film, filters: SearchFilters(type: "TV_SERIES")), "Wrong content type is never restored as a fallback")
        check(!CatalogSearchPolicy.matches(film, filters: SearchFilters(genres: "драма,комедия")), "All selected genres must match")
        check(CatalogSearchPolicy.matches(film, filters: SearchFilters(countries: "США,Россия")), "Any selected country may match")
        let namedGenre = MediaDto(originalId: .string("movie_9"), title: "Комедия", type: "movie", genres: [GenreDto(id: "16", name: "Комедия")])
        check(CatalogSearchPolicy.matches(namedGenre, filters: SearchFilters(type: "FILM", genres: "комедия")), "Named genre wins over a conflicting legacy numeric namespace")
        let china = MediaDto(originalId: .string("movie_10"), title: "Фильм", countries: ["China"])
        check(!CatalogSearchPolicy.matches(china, filters: SearchFilters(countries: "Индия")), "Country matching cannot confuse India IN with a substring of China")
        check(CatalogSearchPolicy.matches(anime, filters: SearchFilters(type: "ANIME", genres: "аниме")), "Japanese animation is recognized without an anime name tag")
        check(!CatalogSearchPolicy.matches(anime, filters: SearchFilters(type: "CARTOON")), "Animation and anime categories remain distinct")
        let sparseAnimation = MediaDto(originalId: .string("movie_3"), title: "Без жанров", type: "movie")
        check(CatalogSearchPolicy.matches(sparseAnimation, filters: SearchFilters(type: "CARTOON"), serverFiltered: true), "Base movie type cannot disprove server animation scope when genre metadata is omitted")
        check(!CatalogSearchPolicy.matches(sparseAnimation, filters: SearchFilters(type: "CARTOON")), "Unfiltered title results still need animation evidence")
        check(MediaDto(title: " ", originalTitle: "Original").displayTitle == "Original", "Blank translated title must not hide a valid original title in cards")
        let unknown = MediaDto(originalId: .string("kp_10"), title: "Нет метаданных")
        for filters in [SearchFilters(ratingFrom: 1), SearchFilters(yearFrom: 2020), SearchFilters(genres: "комедия"), SearchFilters(countries: "Россия"), SearchFilters(type: "TV_SERIES")] {
            check(!CatalogSearchPolicy.matches(unknown, filters: filters), "Missing search metadata cannot prove a selected constraint")
            check(CatalogSearchPolicy.matches(unknown, filters: filters, serverFiltered: true), "Server-filtered browse pages may omit filter metadata")
        }
        check(!CatalogSearchPolicy.matches(film, filters: SearchFilters(yearFrom: 2030), serverFiltered: true), "Known contradictory metadata is rejected even on browse pages")
        let normalized = SearchFilters(type: "movie", ratingFrom: 12, ratingTo: -1, yearFrom: 2026, yearTo: 1900, genres: "комедия,драма").normalized
        check(normalized.type == "FILM" && normalized.ratingFrom == 0 && normalized.ratingTo == 10 && normalized.yearFrom == 1900 && normalized.yearTo == 2026, "Normalize API type and malformed ranges")
        let chipFilters = SearchFilters(type: "FILM", ratingFrom: 7, yearFrom: 2026, yearTo: 2026, genres: "комедия", countries: "Россия")
        check(CatalogSearchFilter.year.label(in: chipFilters) == "2026", "Exact year is visible as a single-year constraint")
        let withoutYear = CatalogSearchFilter.year.removing(from: chipFilters)
        check(withoutYear.yearFrom == nil && withoutYear.yearTo == nil && withoutYear.type == "FILM" && withoutYear.ratingFrom == 7,
              "Removing a filter chip clears both bounds but preserves unrelated constraints")
        let encoded = CatalogSearchRequest.discoveryItems(filters: SearchFilters(ratingFrom: 7.5, yearFrom: 1900, yearTo: 2028, genres: "комедия,драма", countries: "США"), page: 0)
        let params = Dictionary(uniqueKeysWithValues: encoded.map { ($0.name, $0.value ?? "") })
        check(params["page"] == "1" && params["ratingFrom"] == "7.5" && params["yearTo"] == "2028", "Transport uses locale-independent decimals and both bounds")
        var components = URLComponents(string: "https://example.com/search")!
        components.percentEncodedQuery = CatalogSearchRequest.encodedQuery([URLQueryItem(name: "query", value: CatalogSearchQuery.text("Любовь & смерть + жизнь"))])
        check(components.percentEncodedQuery?.contains("%2B") == true && components.percentEncodedQuery?.contains("+") == false,
              "Literal plus is escaped for form-style server query parsers")
        check(URLComponents(url: components.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "Любовь & смерть + жизнь", "Reserved punctuation round-trips without corrupting the query")

        // Delayed transport deliberately ignores cancellation to test generation fencing.
        var pending: [String: CheckedContinuation<MediaResponse, Error>] = [:]
        let race = SearchViewModel(defaults: defaults, historyScope: "race", debounceNanoseconds: 0) { query, _, _ in
            try await withCheckedThrowingContinuation { pending[query] = $0 }
        }
        race.searchQuery = "old"
        await waitUntil { pending["old"] != nil }
        race.searchQuery = "new"
        await waitUntil { pending["new"] != nil }
        pending.removeValue(forKey: "new")!.resume(returning: MediaResponse(results: [series], pages: 1))
        await waitUntil { !race.isLoading }
        pending.removeValue(forKey: "old")!.resume(returning: MediaResponse(results: [film], pages: 9))
        for _ in 0..<20 { await Task.yield() }
        check(race.results.first?.artworkIdentifier == series.artworkIdentifier && race.totalPages == 1, "Late old responses cannot overwrite a newer query, flags or pagination")
        check(race.history.isEmpty, "Typing never records intermediate queries in history")
        race.rememberCurrentQuery()
        check(race.history == ["new"], "Opening/confirming explicitly records the query")
        race.searchQuery = ""
        check(race.results.isEmpty && !race.isLoading && !race.isAppending, "Clearing query invalidates results synchronously before debounce")

        var filteredPending: [String: CheckedContinuation<MediaResponse, Error>] = [:]
        let filterRace = SearchViewModel(defaults: defaults, historyScope: "filterRace", debounceNanoseconds: 0) { _, _, filters in
            try await withCheckedThrowingContinuation { filteredPending[filters.type ?? "all"] = $0 }
        }
        filterRace.searchQuery = "same"
        await waitUntil { filteredPending["all"] != nil }
        filterRace.searchFilters = SearchFilters(type: "TV_SERIES")
        await waitUntil { filteredPending["TV_SERIES"] != nil }
        filteredPending.removeValue(forKey: "TV_SERIES")!.resume(returning: MediaResponse(results: [series], pages: 1))
        await waitUntil { !filterRace.isLoading }
        filteredPending.removeValue(forKey: "all")!.resume(throwing: URLError(.timedOut))
        for _ in 0..<20 { await Task.yield() }
        check(filterRace.results.first?.artworkIdentifier == series.artworkIdentifier && filterRace.error == nil,
              "Late errors from old filters cannot erase filtered results or display a stale failure")
        filterRace.searchQuery = "pending"
        await waitUntil { filteredPending["TV_SERIES"] != nil }
        filterRace.searchQuery = ""; filterRace.searchFilters = SearchFilters()
        filteredPending.removeValue(forKey: "TV_SERIES")!.resume(returning: MediaResponse(results: [series], pages: 1))
        for _ in 0..<20 { await Task.yield() }
        check(filterRace.isDiscovery && filterRace.results.isEmpty && filterRace.error == nil,
              "Clearing all inputs fences an in-flight completion and returns to discovery")

        var requestedPages: [Int] = []
        var failPageTwo = true
        let paging = SearchViewModel(defaults: defaults, historyScope: "paging", debounceNanoseconds: 0) { _, page, _ in
            requestedPages.append(page)
            if page == 2 && failPageTwo { throw URLError(.notConnectedToInternet) }
            return MediaResponse(results: page == 1 ? [film] : [series, series], pages: 2)
        }
        paging.searchQuery = "Рейтинг"
        await paging.performSearch(reset: true)
        await paging.loadNextPage()
        check(paging.page == 1 && paging.error != nil && paging.results.count == 1, "A failed append retains content and cursor")
        failPageTwo = false
        await paging.retry()
        check(requestedPages == [1, 2, 2] && paging.page == 2 && paging.results.count == 2 && paging.error == nil, "Retry repeats failed page, never skips it or duplicates items")
        check(!paging.hasMore && !paging.isAppending, "Last page stops pagination")

        var scanned: [Int] = []
        let sparse = SearchViewModel(defaults: defaults, historyScope: "sparse", debounceNanoseconds: 0) { _, page, _ in
            scanned.append(page)
            return MediaResponse(results: page == 3 ? [film] : [], pages: 10)
        }
        sparse.searchFilters = SearchFilters(yearFrom: 2026)
        await sparse.performSearch(reset: true)
        check(scanned == [1, 2] && sparse.page == 2 && sparse.hasMore && sparse.results.isEmpty, "Bound empty-page scanning and retain explicit continuation")
        await sparse.loadNextPage()
        check(sparse.results.count == 1 && sparse.page == 3, "A matching title beyond the first empty pages is reachable")

        var queries: [String] = []
        let fallback = SearchViewModel(defaults: defaults, historyScope: "fallback", debounceNanoseconds: 0) { query, page, _ in
            queries.append(query)
            return MediaResponse(results: query == "привет" ? [film] : [], pages: query == "привет" ? 2 : 1)
        }
        fallback.searchQuery = "ghbdtn"
        await fallback.performSearch(reset: true)
        check(fallback.resolvedQuery == "привет" && fallback.results.count == 1, "Successful keyboard recovery is disclosed, original input retained")
        await fallback.loadNextPage()
        check(queries == ["ghbdtn", "привет", "привет"], "Pagination freezes the resolved query, never mixes spelling variants")
        fallback.searchQuery = "первый мститель"
        await fallback.performSearch(reset: true)
        check(queries.count >= 4 && queries[3] == "первый мститель" && !queries.dropFirst(3).contains("привет") && fallback.resolvedQuery == nil, "Refining a resolved query never reuses stale resolvedQuery")
        var errors = 0
        let failing = SearchViewModel(defaults: defaults, historyScope: "fail", debounceNanoseconds: 0) { _, _, _ in
            errors += 1; throw URLError(.timedOut)
        }
        failing.searchQuery = "ghbdtn"
        await failing.performSearch(reset: true)
        check(errors == 1 && failing.error != nil && !failing.isLoading, "Network failure is not mistaken for an empty result or retried as a typo")

        var debounceCalls = 0
        let debounced = SearchViewModel(defaults: defaults, historyScope: "history", debounceNanoseconds: 60_000_000_000) { _, _, _ in
            debounceCalls += 1; return MediaResponse(results: [film], pages: 1)
        }
        for query in ["м", "ма", "мат", "матрица"] { debounced.searchQuery = query }
        for _ in 0..<10 { await Task.yield() }
        check(debounceCalls == 0 && debounced.history.isEmpty, "Debounce suppresses keystroke requests and history spam")
        await debounced.submit()
        check(debounceCalls == 1 && debounced.history == ["матрица"], "Submit bypasses debounce exactly once and commits history")
        var preservedDuringTyping = false
        var typingPending: [String: CheckedContinuation<MediaResponse, Error>] = [:]
        let flickerFree = SearchViewModel(defaults: defaults, historyScope: "flickerFree", debounceNanoseconds: 0) { query, _, _ in
            try await withCheckedThrowingContinuation { typingPending[query] = $0 }
        }
        flickerFree.searchQuery = "матрица"
        await waitUntil { typingPending["матрица"] != nil }
        typingPending.removeValue(forKey: "матрица")!.resume(returning: MediaResponse(results: [film], pages: 1))
        await waitUntil { !flickerFree.isLoading }
        flickerFree.searchQuery = "матрица 2"
        preservedDuringTyping = flickerFree.results.first?.artworkIdentifier == film.artworkIdentifier
        check(preservedDuringTyping, "Typing a refined query preserves current results instead of flashing empty loading")
        await waitUntil { typingPending["матрица 2"] != nil }
        typingPending.removeValue(forKey: "матрица 2")!.resume(returning: MediaResponse(results: [series], pages: 1))
        await waitUntil { !flickerFree.isLoading }
        check(flickerFree.results.first?.artworkIdentifier == series.artworkIdentifier, "Refined query replaces preserved results when resolved")
        for i in 0..<25 { debounced.searchQuery = "Запрос \(i)"; debounced.rememberCurrentQuery() }
        debounced.searchQuery = ""
        check(debounced.history.count == 8, "Bound and persist concise recent history")
        let other = SearchViewModel(defaults: defaults, historyScope: "other", loadPage: { _, _, _ in MediaResponse() })
        check(other.history.isEmpty, "Search history is account-isolated")
        debounced.clearHistory()
        check(defaults.stringArray(forKey: "catalog_search_history_v2_history") == [], "History deletion is durable")
        check(CatalogSearchPolicy.merge([film], [series], order: "RATING").first?.artworkIdentifier == series.artworkIdentifier, "Rating sorting is stable over all loaded pages")
        let titleItems = CatalogSearchRequest.items(query: "Матрица", filters: SearchFilters(type: "FILM", order: "RATING", yearTo: 2026, countries: "Россия", studio: "company:1"), page: 1)
        check(!titleItems.contains { $0.name == "order" || $0.name == "studio" }, "Title request never sends unsupported order or studio")
        check(titleItems.contains { $0.name == "countries" } && titleItems.contains { $0.name == "yearTo" }, "Title request sends structural filters to server")
        let cursorItems = CatalogSearchRequest.items(query: "", filters: SearchFilters(type: "ANIME"), page: 9, cursor: "a+b=/")
        check(cursorItems.contains { $0.name == "cursor" && $0.value == "a+b=/" } && !cursorItems.contains { $0.name == "page" }, "Cursor replaces page without dropping filters")
        let modern = try JSONDecoder().decode(MediaResponse.self, from: Data(#"{"results":[],"nextCursor":"next+1","query":{"raw":"матирца","resolved":"матрица","corrected":true,"correction":{"reason":"Опечатка"}},"meta":{"contractVersion":"2026-11-16","sortScope":"window","globalSort":false,"insufficientMetadata":2},"futureField":true}"#.utf8))
        check(modern.nextCursor == "next+1" && modern.meta?.sortScope == "window" && modern.query?.correction?.reason == "Опечатка", "Additive server search metadata decodes alongside unknown future fields")
        var cursorRequests: [String?] = []
        var failCursor = true
        let modernPaging = SearchViewModel(defaults: defaults, historyScope: "modernPaging", debounceNanoseconds: 0,
            cursorLoader: { _, _, _, cursor in
                cursorRequests.append(cursor)
                if cursor != nil && failCursor { throw URLError(.timedOut) }
                return MediaResponse(results: cursor == nil ? [film] : [series], pages: 2,
                    nextCursor: cursor == nil ? "next+1" : nil, meta: modern.meta)
            }, loadPage: { _, _, _ in throw CatalogSearchError.invalidResponse })
        modernPaging.searchFilters = SearchFilters(type: "ANIME", order: "RATING")
        await modernPaging.performSearch(reset: true)
        check(modernPaging.usesLocalSorting && modernPaging.nextCursor == "next+1", "Window scope disclosure comes from server metadata")
        await modernPaging.loadNextPage()
        check(modernPaging.page == 1 && modernPaging.nextCursor == "next+1", "Failed append retains opaque cursor")
        failCursor = false
        await modernPaging.retry()
        check(cursorRequests.count == 3 && cursorRequests[0] == nil && cursorRequests[1] == "next+1" && cursorRequests[2] == "next+1", "Cursor retry repeats exact continuation")
        check(modernPaging.results.map(\.artworkIdentifier) == [film.artworkIdentifier, series.artworkIdentifier], "Discovery keeps server order rather than reranking by client rating")
        var modernQueries: [String] = []
        let correctedSearch = SearchViewModel(defaults: defaults, historyScope: "modernCorrection", debounceNanoseconds: 0) { query, page, _ in
            modernQueries.append(query)
            return MediaResponse(results: page == 1 ? [film] : [series], pages: 2, query: page == 1 ? modern.query : nil, meta: modern.meta)
        }
        correctedSearch.searchQuery = "матирца"
        await correctedSearch.performSearch(reset: true)
        await correctedSearch.loadNextPage()
        check(modernQueries == ["матирца", "матрица"] && correctedSearch.originalQuery == "матирца" && correctedSearch.correctionReason == "Опечатка", "Server correction freezes resolved paging and retains original/reason on append")
        var noDoubleCorrectionCalls = 0
        let noDoubleCorrection = SearchViewModel(defaults: defaults, historyScope: "noDoubleCorrection", debounceNanoseconds: 0) { _, _, _ in
            noDoubleCorrectionCalls += 1
            return MediaResponse(results: [], pages: 1, query: modern.query, meta: modern.meta)
        }
        noDoubleCorrection.searchQuery = "ghbdtn"
        await noDoubleCorrection.performSearch(reset: true)
        check(noDoubleCorrectionCalls == 1, "Modern server responses never trigger a second local correction")
        let invalidSearch = SearchViewModel(defaults: defaults, historyScope: "invalidSearch", debounceNanoseconds: 0) { _, _, _ in
            throw CatalogServerError(code: "unknown_country", message: "technical internal details")
        }
        invalidSearch.searchQuery = "Фильм"
        await invalidSearch.performSearch(reset: true)
        check(invalidSearch.isInvalidRequest && invalidSearch.error?.contains("страну") == true, "Invalid parameter is an actionable error, not empty results or leaked diagnostics")
        var pendingSuggestions: [String: CheckedContinuation<[CatalogSearchSuggestion], Error>] = [:]
        let suggested = SearchViewModel(defaults: defaults, historyScope: "suggestions", debounceNanoseconds: 0,
            suggestionsLoader: { query in
                try await withCheckedThrowingContinuation { pendingSuggestions[query] = $0 }
            }, loadPage: { _, _, _ in MediaResponse(results: [], pages: 1, meta: modern.meta) })
        suggested.searchQuery = "старая"
        try await Task.sleep(nanoseconds: 350_000_000)
        await waitUntil { pendingSuggestions["старая"] != nil }
        suggested.searchQuery = "новая"
        try await Task.sleep(nanoseconds: 350_000_000)
        await waitUntil { pendingSuggestions["новая"] != nil }
        pendingSuggestions.removeValue(forKey: "новая")!.resume(returning: [CatalogSearchSuggestion(movie: MediaDto(originalId: .string("70001"), title: "Новая подсказка", type: "movie")), CatalogSearchSuggestion(movie: MediaDto(originalId: .string("70001"), title: "Новая подсказка", type: "movie"))])
        await waitUntil { !suggested.serverSuggestions.isEmpty }
        pendingSuggestions.removeValue(forKey: "старая")!.resume(returning: [CatalogSearchSuggestion(movie: MediaDto(originalId: .string("70002"), title: "Старая подсказка", type: "movie"))])
        for _ in 0..<20 { await Task.yield() }
        check(suggested.catalogSuggestions.map(\.title) == ["Новая подсказка"], "Server suggestions deduplicate and fence stale completions")
        suggested.searchQuery = ""
        check(suggested.serverSuggestions.isEmpty, "Clearing input synchronously clears server suggestions")
        // Reported device regression: full offered title gives no text hit,
        // while a franchise query returns the same typed project.
        // IDs here are synthetic, not a claim of live-catalog acceptance.
        let spider = MediaDto(originalId: .string("999001"), title: "Человек-паук: Новый день", originalTitle: "Spider-Man: Brand New Day", year: .int(2026), type: "movie")
        let spiderTv = MediaDto(originalId: .string("999001"), title: spider.title, year: .int(2026), type: "tv")
        let spiderRemake = MediaDto(originalId: .string("999002"), title: spider.title, year: .int(2030), type: "movie")
        let typedSuggestions = CatalogSearchSuggestion.unique([.init(movie: spider), .init(movie: spiderTv), .init(movie: spiderRemake), .init(movie: spider), .init(completion: "матирца"), .init(completion: "матирца")])
        check(typedSuggestions.count == 4 && typedSuggestions.prefix(3).allSatisfy { $0.movie != nil }, "Suggestions retain typed identity, remakes and text corrections separately")
        let invalidSuggestion = CatalogSearchSuggestion(movie: MediaDto(title: "Без ID"))
        check(invalidSuggestion.movie == nil, "A title without a verified typed ID is only a completion, never a details link")
        check(CatalogExactTitleRecovery.matches("Человек паук: Новый день", in: [spider]).count == 1, "Full-title equality tolerates punctuation without removing any words")
        check(CatalogExactTitleRecovery.matches("Spider-Man: Brand New Day", in: [spider]).count == 1, "Original-title equality can recover the same typed project")
        check(CatalogExactTitleRecovery.matches("Человек-паук", in: [spider]).isEmpty, "A franchise prefix is not an exact full-title recovery")
        check(CatalogExactTitleRecovery.matches("Челвоек-паук: Новый день", in: [spider]).isEmpty, "Recovery is not a second fuzzy correction")
        check(CatalogExactTitleRecovery.matches(spider.displayTitle, in: [spider, spiderTv, spiderRemake]).count == 3, "Same-name matches are not collapsed by title or numeric ID")
        var exactLookupCount = 0
        var exactDiagnostics: [String] = []
        let exactLookup = SearchViewModel(defaults: defaults, historyScope: "exactLookup", debounceNanoseconds: 0,
            suggestionsLoader: { _ in
                exactLookupCount += 1
                return [.init(movie: spider), .init(movie: spiderTv), .init(completion: spider.displayTitle)]
            }, diagnostic: { exactDiagnostics.append($0) },
            loadPage: { _, _, _ in MediaResponse(results: [], pages: 1, meta: modern.meta) })
        exactLookup.searchQuery = spider.displayTitle
        await exactLookup.performSearch(reset: true)
        check(exactLookup.results.count == 2 && exactLookup.recoveredExactTitle && !exactLookup.hasMore, "A manually entered full title recovers exact typed server suggestions after terminal empty success")
        check(exactLookupCount == 1 && exactLookup.resolvedQuery == nil && exactLookup.error == nil, "Exact reconciliation does not rewrite the user's query or paginate another spelling")
        check(!exactDiagnostics.isEmpty && exactDiagnostics.allSatisfy { !$0.contains(spider.displayTitle) && !$0.contains("999001") }, "Diagnostic events contain counts/flags, not query text or title identities")
        exactLookup.searchQuery = ""
        var shortThenFullRequests: [String] = []
        let shortThenFull = SearchViewModel(defaults: defaults, historyScope: "shortThenFull", debounceNanoseconds: 0) { query, _, _ in
            shortThenFullRequests.append(query)
            return MediaResponse(results: query == "Человек-паук" ? [spider] : [], pages: 1, meta: modern.meta)
        }
        shortThenFull.searchQuery = "Человек-паук"
        await shortThenFull.performSearch(reset: true)
        shortThenFull.searchQuery = spider.displayTitle
        await shortThenFull.performSearch(reset: true)
        check(shortThenFull.results.first?.artworkIdentifier == spider.artworkIdentifier && shortThenFull.recoveredExactTitle, "A previously observed full title survives a later empty full-title query")
        check(shortThenFullRequests == ["Человек-паук", spider.displayTitle], "Recovery never retries a truncated franchise query")
        var protectedLookups = 0
        let protectedRecovery = SearchViewModel(defaults: defaults, historyScope: "protectedRecovery", debounceNanoseconds: 0,
            suggestionsLoader: { _ in protectedLookups += 1; return [.init(movie: spider)] },
            loadPage: { _, _, _ in MediaResponse(results: [], pages: 1, meta: modern.meta) })
        protectedRecovery.searchFilters = SearchFilters(countries: "Россия")
        protectedRecovery.searchQuery = spider.displayTitle
        await protectedRecovery.performSearch(reset: true)
        check(protectedRecovery.results.isEmpty && !protectedRecovery.recoveredExactTitle && protectedLookups == 0, "Unknown-country suggestions never bypass an active country filter")
        protectedRecovery.searchQuery = ""
        var failedLookups = 0
        let failedRecovery = SearchViewModel(defaults: defaults, historyScope: "failedRecovery", debounceNanoseconds: 0,
            suggestionsLoader: { _ in failedLookups += 1; return [.init(movie: spider)] },
            loadPage: { _, _, _ in throw URLError(.timedOut) })
        failedRecovery.searchQuery = spider.displayTitle
        await failedRecovery.performSearch(reset: true)
        check(failedRecovery.error != nil && failedRecovery.results.isEmpty && failedLookups == 0, "A primary transport failure is never hidden by a suggestion hit")
        failedRecovery.searchQuery = ""
        var paginationLookups = 0
        let pagedEmpty = SearchViewModel(defaults: defaults, historyScope: "pagedEmpty", debounceNanoseconds: 0,
            suggestionsLoader: { _ in paginationLookups += 1; return [.init(movie: spider)] },
            loadPage: { _, _, _ in MediaResponse(results: [], pages: 2, meta: modern.meta) })
        pagedEmpty.searchQuery = spider.displayTitle
        await pagedEmpty.performSearch(reset: true)
        check(pagedEmpty.results.isEmpty && pagedEmpty.page == 2 && paginationLookups == 0, "Known later pages are scanned normally, not replaced with first-page suggestions")
        pagedEmpty.searchQuery = ""
        var suggestionFailureCount = 0
        let brokenSuggestions = SearchViewModel(defaults: defaults, historyScope: "brokenSuggestions", debounceNanoseconds: 0,
            suggestionsLoader: { _ in suggestionFailureCount += 1; throw URLError(.notConnectedToInternet) },
            loadPage: { _, _, _ in MediaResponse(results: [], pages: 1, meta: modern.meta) })
        brokenSuggestions.searchQuery = spider.displayTitle
        await brokenSuggestions.performSearch(reset: true)
        check(brokenSuggestions.results.isEmpty && brokenSuggestions.error == nil && suggestionFailureCount == 1, "Optional suggestion failure preserves the successful primary empty answer")
        brokenSuggestions.searchQuery = ""
        var recoveryContinuation: CheckedContinuation<[CatalogSearchSuggestion], Error>?
        let recoveryRace = SearchViewModel(defaults: defaults, historyScope: "recoveryRace", debounceNanoseconds: 0,
            suggestionsLoader: { _ in try await withCheckedThrowingContinuation { recoveryContinuation = $0 } },
            loadPage: { query, _, _ in MediaResponse(results: query == "Новый запрос" ? [series] : [], pages: 1, meta: modern.meta) })
        recoveryRace.searchQuery = spider.displayTitle
        await waitUntil { recoveryContinuation != nil }
        recoveryRace.searchQuery = "Новый запрос"
        await recoveryRace.performSearch(reset: true)
        recoveryContinuation!.resume(returning: [.init(movie: spider)])
        for _ in 0..<30 { await Task.yield() }
        check(recoveryRace.results.first?.artworkIdentifier == series.artworkIdentifier && !recoveryRace.recoveredExactTitle, "Late full-title recovery cannot overwrite a new query")
        recoveryRace.searchQuery = ""
        // User's actual entry point: film proposals while the field is EMPTY.
        var discoverySearchCalls = 0
        let emptyField = SearchViewModel(defaults: defaults, historyScope: "emptyField", debounceNanoseconds: 0) { _, _, _ in
            discoverySearchCalls += 1
            return MediaResponse(results: [], pages: 1, meta: modern.meta)
        }
        emptyField.setDiscoveryMovies([spider, spiderTv, spiderRemake, spider, MediaDto(title: "Без ID")])
        check(emptyField.discoveryMovies.count == 3 && emptyField.catalogSuggestions.count == 3, "Empty-field popular film proposals retain typed IDs and separate remakes/movie/TV")
        check(emptyField.catalogSuggestions.allSatisfy { $0.movie != nil }, "Every empty-field film proposal is a real typed card, not a completion")
        let emptyDestination = CatalogSearchDestination(spider)!
        emptyField.openSuggestion(spider)
        for _ in 0..<20 { await Task.yield() }
        check(emptyField.suggestionDestination == emptyDestination && emptyField.searchQuery.isEmpty && discoverySearchCalls == 0, "Tapping an empty-field movie navigates immediately without changing query or starting text search")
        check(emptyField.history == [spider.displayTitle], "Opening a film explicitly remembers its title without completing the search field")
        emptyField.suggestionDestination = nil
        emptyField.openSuggestion(spiderTv)
        check(emptyField.suggestionDestination?.mediaType == "tv" && emptyField.suggestionDestination?.movieId == spiderTv.id, "Same numeric TV ID opens the TV namespace, not the movie")
        emptyField.suggestionDestination = nil
        emptyField.searchQuery = spider.displayTitle
        await emptyField.submit()
        check(emptyField.results.first?.artworkIdentifier == spider.artworkIdentifier && emptyField.recoveredExactTitle, "Manually submitting a popular full title recovers from typed discovery data even when text search is empty")
        check(discoverySearchCalls == 1, "Submitting the full title performs one original query and no truncated retries")
        emptyField.openSuggestion(spiderRemake)
        check(emptyField.searchQuery == spider.displayTitle && emptyField.results.count == 3 && emptyField.suggestionDestination?.movieId == spiderRemake.id, "Navigation neither overwrites active text/results nor confuses a same-name remake")
        let noiseResponse = try JSONDecoder().decode(SearchSuggestionsResponse.self, from: Data(#"{"suggestions":[],"query":{"corrections":[{"query":"chelovek-pauk: novyi den"},{"query":"xtkjdtr-gfer: yjdsb ltym"}]}}"#.utf8))
        check(CatalogSearchSuggestion.fromServer(noiseResponse).isEmpty, "Unverified transliteration and wrong-layout transformations are not user-facing movie suggestions")
        let validResponse = SearchSuggestionsResponse(suggestions: [spider, spiderTv], query: noiseResponse.query)
        check(CatalogSearchSuggestion.fromServer(validResponse).count == 2, "Filtering speculative transforms does not hide real typed movie/TV hits")
        check(CatalogSearchSuggestion.catalogHits([.init(completion: "xtkjdtr-gfer: yjdsb ltym"), .init(movie: spider)], query: "").count == 1, "The UI policy rejects speculative completions even from an injected/legacy adapter")
        check(CatalogSearchSuggestion.catalogHits([.init(movie: spider)], query: spider.displayTitle).count == 1, "An exact full title remains offered as a typed project, not excluded like a history completion")
        check(CatalogSearchSuggestion.catalogHits([.init(movie: spider)], query: "Spider-Man: Brand New").count == 1, "Original title prefixes retain their associated typed destination")
        check(CatalogSearchSuggestion.catalogHits([.init(movie: spider)], query: "Матрица").isEmpty, "Unrelated local popular projects do not leak into typed-query suggestions")
        check(emptyField.historySuggestions.allSatisfy { !$0.contains("xtkjdtr") && !$0.contains("chelovek") }, "History suggestions contain only actual explicit user actions, never generated transforms")
        let independent = SearchViewModel(defaults: defaults, historyScope: "independentDiscovery", loadPage: { _, _, _ in MediaResponse() })
        check(independent.catalogSuggestions.isEmpty && independent.suggestionDestination == nil, "Typed discovery cards and navigation are isolated to the current account VM")
        let noIdentity = MediaDto(title: "Без ID")
        independent.openSuggestion(noIdentity)
        check(independent.suggestionDestination == nil && independent.history.isEmpty, "Invalid catalog identity cannot open guessed details or create history")
        let yearDiscoverItems = CatalogSearchRequest.discoveryItems(filters: SearchFilters(order: "YEAR"), page: 1)
        check(yearDiscoverItems.contains { $0.name == "release" && $0.value == "released" }, "Year sorting defaults to released titles to avoid future stubs")
        let futureYearItems = CatalogSearchRequest.discoveryItems(filters: SearchFilters(order: "YEAR", yearFrom: 2030), page: 1)
        check(!futureYearItems.contains { $0.name == "release" && $0.value == "released" }, "Explicit future year range preserves upcoming scope")
        // The actual discovery route, not a second hand-maintained tile model.
        let genreCategories = CatalogGenreDiscovery.discoveryCases
        let artworkCategories = CatalogGenreDiscovery.allCases
        let expectedGenreTitles = [
            "Боевик", "Комедия", "Драма", "Фантастика", "Триллер", "Ужасы", "Детектив",
            "Мелодрама", "Приключения", "Фэнтези", "Мультфильм", "Криминал", "Семейный", "Аниме",
            "Документальный", "История", "Музыка", "Военный", "Вестерн", "Телефильм",
            "Детский", "Реалити", "Ток-шоу", "Новости", "Мыльная опера"
        ]
        check(genreCategories.map(\.title) == expectedGenreTitles && Set(genreCategories.map(\.id)).count == 25,
              "Discovery includes exactly the 25 selected genre/format identities in the intended order")
        check(CatalogGenreDiscovery.genres.count == 19 && CatalogGenreDiscovery.formats.count == 6 &&
              CatalogGenreDiscovery.genres + CatalogGenreDiscovery.formats == genreCategories,
              "No omitted or duplicate artwork in the two rails")
        let detailOnly: Set<CatalogGenreDiscovery> = [.actionAdventureTV, .scifiFantasyTV, .warPoliticsTV]
        check(Set(artworkCategories.filter { $0.isDetailOnly }) == detailOnly &&
              Set(artworkCategories.map { $0.assetName }).count == 28 &&
              Set(genreCategories).isDisjoint(with: detailOnly),
              "All 28 wordmarks have unique assets; the three composite TV labels do not duplicate discovery links")
        // The API's real TMDB labels and exact legacy aliases select artwork,
        // never by substring or guessed category.
        for category in genreCategories {
            check(CatalogGenreDiscovery.wordmark(for: category.title) == category &&
                  CatalogGenreDiscovery.wordmark(for: category.routeGenre) == category &&
                  CatalogGenreDiscovery.presentationTitle(for: category.title) == category.title,
                  "Discovery and detail labels resolve to the same artwork: \(category.title)")
        }
        let genreAliases: [(String, CatalogGenreDiscovery)] = [
            ("28", .action), ("12", .adventure), ("16", .animation), ("35", .comedy),
            ("80", .crime), ("99", .documentary), ("18", .drama), ("10751", .family),
            ("14", .fantasy), ("36", .history), ("27", .horror), ("10402", .music),
            ("9648", .mystery), ("10749", .romance), ("878", .scifi), ("10770", .tvMovie),
            ("53", .thriller), ("10752", .war), ("37", .western), ("10762", .kids),
            ("10763", .news), ("10764", .reality), ("10766", .soap), ("10767", .talk),
            (" SCI-FI ", .scifi), ("  РЕАЛИТИ-ШОУ ", .reality), ("animation", .animation),
            ("детские", .kids), ("исторический", .history), ("soap opera", .soap),
            ("talk show", .talk), ("anime", .anime)
        ]
        for (alias, expected) in genreAliases {
            check(CatalogGenreDiscovery.wordmark(for: alias) == expected &&
                  CatalogGenreDiscovery.presentationTitle(for: alias) == expected.title,
                  "Exact supported detail alias selects the approved artwork: \(alias)")
        }
        let compositeGenres: [(String, CatalogGenreDiscovery)] = [
            ("10759", .actionAdventureTV), ("боевик и приключения", .actionAdventureTV),
            ("Action & Adventure", .actionAdventureTV),
            ("10765", .scifiFantasyTV), ("НФ и Фэнтези", .scifiFantasyTV),
            ("Sci-Fi & Fantasy", .scifiFantasyTV), ("научная фантастика и фэнтези", .scifiFantasyTV),
            ("10768", .warPoliticsTV), ("война и политика", .warPoliticsTV),
            ("War & Politics", .warPoliticsTV)
        ]
        for (raw, expected) in compositeGenres {
            check(CatalogGenreDiscovery.wordmark(for: raw) == expected &&
                  CatalogGenreDiscovery.presentationTitle(for: raw) == expected.title &&
                  expected.requiredBranch == "tv" && expected.isDetailOnly,
                  "Combined TV genres resolve to dedicated complete artwork without changing discovery: \(raw)")
        }
        check(CatalogGenreDiscovery.wordmark(for: "Музыкальная комедия") == nil &&
              CatalogGenreDiscovery.presentationTitle(for: "Музыкальная комедия") == "Музыкальная комедия",
              "An unknown combined label never guesses an approved logo by substring")
        // The legacy detail catalog deliberately sends the original label and
        // media type, even if a different short title was selected for art.
        let detailRoutes: [(String, String, String)] = [
            ("реалити-шоу", "tv", "TV_SERIES"), ("НФ и Фэнтези", "tv", "TV_SERIES"),
            ("боевик и приключения", "tv", "TV_SERIES"), ("война и политика", "tv", "TV_SERIES"),
            ("детский", "tv", "TV_SERIES"), ("история", "movie", "FILM"),
            ("фантастика", "movie", "FILM")
        ]
        for (genre, mediaType, normalizedType) in detailRoutes {
            let filters = SearchFilters(type: mediaType, genres: genre)
            for page in [1, 2] {
                let query = CatalogSearchRequest.discoveryItems(filters: filters, page: page)
                check(query.first(where: { $0.name == "genres" })?.value == genre.lowercased() &&
                      query.first(where: { $0.name == "type" })?.value == normalizedType,
                      "Detail route keeps its exact original genre and movie/TV scope on each page")
            }
        }
        let tvKids = MediaDto(originalId: .string("tv_101"), title: "Kids", type: "tv",
                              genres: [GenreDto(id: "10762", name: nil), GenreDto(id: "16", name: nil)])
        let familyMovie = MediaDto(originalId: .string("movie_101"), title: "Family", type: "movie",
                                   genres: [GenreDto(id: "10751", name: nil)])
        let historicalMovie = MediaDto(originalId: .string("movie_102"), title: "History", type: "movie",
                                      genres: [GenreDto(id: "36", name: nil), GenreDto(id: "16", name: nil)])
        let historicalTv = MediaDto(originalId: .string("tv_102"), title: "History", type: "tv",
                                   genres: [GenreDto(id: "36", name: nil)])
        check(CatalogGenreDiscovery.kids.accepts(tvKids) && !CatalogGenreDiscovery.kids.accepts(familyMovie),
              "Kids is TV only, including animated Kids, never broad movie Family")
        check(CatalogGenreDiscovery.history.accepts(historicalMovie) && !CatalogGenreDiscovery.history.accepts(historicalTv),
              "History is movie only without throwing out genuine historical animation")
        let tvFormats: [CatalogGenreDiscovery] = [.reality, .talk, .news, .soap]
        check(CatalogGenreDiscovery.music.requiredBranch == "movie" &&
              CatalogGenreDiscovery.tvMovie.requiredBranch == "movie" &&
              tvFormats.allSatisfy { $0.requiredBranch == "tv" },
              "The branch-specific catalog formats cannot accept opposite-namespace cards")
        check(CatalogSearchPolicy.matches(tvKids, filters: CatalogGenreDiscovery.kids.filters, serverFiltered: true) &&
              !CatalogSearchPolicy.matches(familyMovie, filters: CatalogGenreDiscovery.kids.filters, serverFiltered: true) &&
              CatalogSearchPolicy.matches(historicalMovie, filters: CatalogGenreDiscovery.history.filters, serverFiltered: true),
              "Even the legacy metadata adapter understands the typed genre tokens")
        for category in genreCategories {
            let query = CatalogSearchRequest.discoveryItems(filters: category.filters, page: 2)
            let expected = category == .kids ? "kids_tv" : category == .history ? "history_movie" : category.title.lowercased()
            check(query.first(where: { $0.name == "genres" })?.value == expected &&
                  !query.contains(where: { $0.name == "type" }) &&
                  query.contains(where: { $0.name == "page" && $0.value == "2" }),
                  "Exact genre token survives actual discovery request without live-action scope: \(category.title)")
        }

        // Decode and render the real compiled-design inputs (all 56 vector
        // PDFs) at the same 3x geometry used by the search wordmark tiles.
        let assets = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("sloosh/Resources/Assets.xcassets")
        let files = try FileManager.default.contentsOfDirectory(atPath: assets.path)
        check(Set(files.filter { $0.hasPrefix("GenreMark-") }) ==
              Set(artworkCategories.map { $0.assetName + ".imageset" }),
              "Every discovery or detail mark has one and only one bundled imageset")
        func genrePDF(_ url: URL) -> CGImage {
            guard let document = CGPDFDocument(url as CFURL), document.numberOfPages == 1,
                  let page = document.page(at: 1) else { fatalError("Missing or unreadable genre vector PDF: \(url)") }
            let box = page.getBoxRect(.mediaBox)
            check(abs(box.width - 128) < 0.01 && abs(box.height - 48) < 0.01,
                  "Genre PDFs carry the common 128 x 48 pt optical slot")
            guard let context = CGContext(data: nil, width: 384, height: 144,
                                          bitsPerComponent: 8, bytesPerRow: 384 * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                fatalError("Could not allocate the genre PDF render surface")
            }
            context.clear(CGRect(x: 0, y: 0, width: 384, height: 144))
            context.scaleBy(x: 3, y: 3)
            context.drawPDFPage(page)
            guard let image = context.makeImage() else { fatalError("Could not render genre PDF") }
            return image
        }
        var actualHistoryDark: CGImage?
        for category in artworkCategories {
            let folder = assets.appendingPathComponent(category.assetName + ".imageset")
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("Contents.json")))
            guard let catalog = json as? [String: Any],
                  let variants = catalog["images"] as? [[String: Any]],
                  let properties = catalog["properties"] as? [String: Any] else {
                fatalError("Invalid asset catalog JSON")
            }
            let darkAppearance = variants.last?["appearances"] as? [[String: String]]
            let vectorPreserved = properties["preserves-vector-representation"] as? Bool
            let originalIntent = properties["template-rendering-intent"] as? String
            check(variants.count == 2 && variants.first?["filename"] as? String == "light.pdf" &&
                  variants.last?["filename"] as? String == "dark.pdf" &&
                  darkAppearance == [["appearance": "luminosity", "value": "dark"]] &&
                  vectorPreserved == true && originalIntent == "original",
                  "Actual asset catalog selects the original high-contrast vector variant for \(category.title)")
            let light = genrePDF(folder.appendingPathComponent("light.pdf"))
            let dark = genrePDF(folder.appendingPathComponent("dark.pdf"))
            let lightPixels = rasterPixels(light), darkPixels = rasterPixels(dark)
            var opaqueInk = 0, clearArea = 0, coverageDifferences = 0, wrongColor = 0
            for i in stride(from: 0, to: lightPixels.count, by: 4) {
                let la = lightPixels[i+3], da = darkPixels[i+3]
                if (la > 127) != (da > 127) { coverageDifferences += 1 }
                if la < 8 && da < 8 { clearArea += 1 }
                if la > 245 && da > 245 {
                    opaqueInk += 1
                    if lightPixels[i] > 10 || lightPixels[i+1] > 10 || lightPixels[i+2] > 10 ||
                        darkPixels[i] < 235 || darkPixels[i+1] < 235 || darkPixels[i+2] < 235 {
                        wrongColor += 1
                    }
                }
            }
            check(opaqueInk > 300 && clearArea > 300 && wrongColor == 0 && coverageDifferences < 100,
                  "Real PDF pixels have visible black/white ink, transparency and matching contours: \(category.title)")
            if category == .history { actualHistoryDark = dark }
        }
        // Render the actual shared SwiftUI component with real accepted vector
        // artwork and missing artwork. It must not depend on remote loading or
        // introduce a second text caption, and the slot may never collapse.
        func genreTileRaster(artwork: Image?, dark: Bool, accessibility: Bool = false) -> (CGImage, [UInt8]) {
            let view = GenreWordmark(category: .history, width: 128, height: 48, artwork: artwork)
                .environment(\.dynamicTypeSize, accessibility ? .accessibility1 : .large)
                .environment(\.colorScheme, dark ? .dark : .light)
                .background(dark ? Color.black : Color.white)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            guard let image = renderer.cgImage else { fatalError("The genre wordmark did not render") }
            return (image, rasterPixels(image))
        }
        guard let actualHistoryDark else { fatalError("History artwork is missing") }
        let genreImage = Image(decorative: actualHistoryDark, scale: 3)
        let loadedGenre = genreTileRaster(artwork: genreImage, dark: true)
        let missingGenre = genreTileRaster(artwork: nil, dark: true)
        let accessibleGenre = genreTileRaster(artwork: genreImage, dark: true, accessibility: true)
        let lightMissingGenre = genreTileRaster(artwork: nil, dark: false)
        check(loadedGenre.0.width == 128 && loadedGenre.0.height == 48 &&
              missingGenre.0.width == 128 && missingGenre.0.height == 48 &&
              brightInk(loadedGenre.1) > 30 && brightInk(missingGenre.1) > 30 &&
              loadedGenre.1 != missingGenre.1,
              "The real SwiftUI wordmark replaces the fallback and both have the same visible fixed slot")
        check(brightInk(accessibleGenre.1) > 15 && stride(from: 0, to: lightMissingGenre.1.count, by: 4).contains {
            lightMissingGenre.1[$0] < 60 && lightMissingGenre.1[$0+1] < 60 && lightMissingGenre.1[$0+2] < 60
        }, "Missing artwork and accessibility-size text stay legible in both appearances")

        func detailGenreRaster(title: String, artwork: Image?, dark: Bool) -> (CGImage, [UInt8]) {
            let view = GenreWordmark(title: title, width: 100, height: 38, artwork: artwork)
                .environment(\.dynamicTypeSize, .large)
                .environment(\.colorScheme, dark ? .dark : .light)
                .frame(width: 108, height: 44)
                .background(dark ? Color(red: 0.25, green: 0.17, blue: 0.12) : Color.white)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            guard let image = renderer.cgImage else { fatalError("The detail genre mark did not render") }
            return (image, rasterPixels(image))
        }
        let detailGenreLogo = detailGenreRaster(title: "История", artwork: genreImage, dark: true)
        let detailGenreFallback = detailGenreRaster(title: "История", artwork: nil, dark: true)
        check(detailGenreLogo.0.width == 108 && detailGenreLogo.0.height == 44 &&
              detailGenreFallback.0.width == 108 && detailGenreFallback.0.height == 44 &&
              brightInk(detailGenreLogo.1) > 30 && brightInk(detailGenreFallback.1) > 30 &&
              detailGenreLogo.1 != detailGenreFallback.1,
              "The same approved art or readable fallback occupies a stable, compact detail hit area")
        let combinedTitles = ["НФ и фэнтези", "Боевик и приключения", "Война и политика"]
        for title in combinedTitles {
            let plan = CatalogWordmarkLayout.fit(title: title, in: CGSize(width: 100, height: 38))
            check(!plan.isTruncated && !plan.lines.isEmpty &&
                  plan.inkSize.width <= 100.01 && plan.inkSize.height <= 38.01,
                  "Combined detail label fits the complete title, not a truncated word: \(title)")
            let combinedDark = detailGenreRaster(title: title, artwork: nil, dark: true)
            let combinedLight = detailGenreRaster(title: title, artwork: nil, dark: false)
            let darkInk = stride(from: 0, to: combinedLight.1.count, by: 4).filter {
                combinedLight.1[$0] < 60 && combinedLight.1[$0+1] < 60 && combinedLight.1[$0+2] < 60
            }.count
            check(brightInk(combinedDark.1) > 15 && darkInk > 15,
                  "When artwork is unavailable the complete title remains visible in both themes without a plate")
        }

        let searchViewSource = try String(contentsOfFile: "sloosh/Sources/UI/Search/SearchView.swift", encoding: .utf8)
        check(!searchViewSource.contains(".searchSuggestions {") && searchViewSource.contains("GenreCatalogView") && searchViewSource.contains("StudioCatalogView") && searchViewSource.contains(".navigationDestination(item: $viewModel.suggestionDestination)"), "Discovery uses clean typed navigation without jarring suggestion overlays")
        check(!searchViewSource.contains("insufficientMetadata") && searchViewSource.contains("MoviePosterCardPlaceholder()"), "Search uses poster skeletons and omits internal metadata diagnostics")
        check(!searchViewSource.contains(".ultraThinMaterial") && !searchViewSource.contains("design: .rounded"), "Search UI complies with design system rules")
        check(searchViewSource.contains(".scrollClipDisabled()") && searchViewSource.contains(".scrollEdgeEffectStyle(.soft, for: .all)") && !searchViewSource.contains(".scrollEdgeEffectStyle(.soft, for: .bottom)"), "Search glass rails disable scroll clipping and use soft edges on all sides")
        check(!searchViewSource.contains(".buttonStyle(.cardPress)") &&
              searchViewSource.contains("GenreWordmarkRail(title: \"Жанры\", categories: CatalogGenreDiscovery.genres)") &&
              searchViewSource.contains("GenreWordmarkRail(title: \"ТВ и форматы\", categories: CatalogGenreDiscovery.formats)") &&
              searchViewSource.contains("LazyHGrid(rows: rows, spacing: 12)") &&
              searchViewSource.contains("GenreCatalogView(category: category)") &&
              searchViewSource.contains(".buttonStyle(.wordmarkPress)") &&
              searchViewSource.contains(".accessibilityLabel(Text(category.title))"),
              "Search uses two horizontal accessible genre wordmark rows with shared press feedback")
        let genreCatalogSource = try String(contentsOfFile: "sloosh/Sources/UI/Details/GenreCatalogView.swift", encoding: .utf8)
        check(genreCatalogSource.contains("discoveryCategory?.filters ?? SearchFilters(type: mediaType, genres: genre)") &&
              genreCatalogSource.contains("discoveryCategory?.accepts(item) != false") &&
              genreCatalogSource.contains("discoveryCategory ?? CatalogGenreDiscovery.wordmark(for: genre)") &&
              genreCatalogSource.contains("GenreWordmark(category: wordmarkCategory, width: 128, height: 30)") &&
              genreCatalogSource.contains("Set(replacing ? [] : items.map(\\.artworkIdentifier))") &&
              genreCatalogSource.contains("existing.insert($0.artworkIdentifier).inserted") &&
              genreCatalogSource.contains("filterValidItems(response.allItems)") &&
              genreCatalogSource.contains("filters: filters, cursor: requestCursor") &&
              genreCatalogSource.contains("nextCursor = requestCursor"),
              "Opened genre catalog uses the selected route, correct branch, typed pagination identity and compact logo header")
        guard let brandRailStart = searchViewSource.range(of: "private struct StudioBrandRail: View {") else {
            fatalError("Missing discovery studio/streaming rail")
        }
        let brandRailSource = String(searchViewSource[brandRailStart.lowerBound...])
        check(searchViewSource.contains("StudioBrandRail(title: \"Студии\", brands: studioBrands.filter { !$0.isNetwork })")
              && searchViewSource.contains("StudioBrandRail(title: \"Стриминги\", brands: studioBrands.filter { $0.isNetwork })")
              && brandRailSource.contains("StudioBrandWordmark(")
              && brandRailSource.contains("LazyHStack(spacing: 12)")
              && brandRailSource.contains("NavigationLink(destination: StudioCatalogView(brand: brand))"),
              "The same studio/network identities stay accessible via distinct lazy horizontal brand rails")
        check(brandRailSource.contains("scaledTileWidth: CGFloat = 140")
              && brandRailSource.contains("scaledTileHeight: CGFloat = 58")
              && brandRailSource.contains("width: tileWidth - 12")
              && brandRailSource.contains("height: tileHeight - 10")
              && brandRailSource.contains(".frame(width: tileWidth, height: tileHeight)")
              && brandRailSource.contains(".contentShape(Rectangle())")
              && brandRailSource.contains(".buttonStyle(.wordmarkPress)")
              && brandRailSource.contains(".accessibilityLabel(Text(brand.name))")
              && !brandRailSource.contains(".glassEffect(")
              && !brandRailSource.contains(".background(")
              && !brandRailSource.contains(".buttonStyle(.glassPress)"),
              "Discovery brand wordmarks have the same rhythm, full hit targets and quiet press response as genres, with no plates")
        let brandViewSource = try String(contentsOfFile: "sloosh/Sources/UI/Shared/StudioBrandLogo.swift", encoding: .utf8)
        check(brandViewSource.contains("brand.logoURL(for: colorScheme == .dark ? .dark : .light)")
              && brandViewSource.contains("fallbackUrl: brand.fallbackLogoURL")
              && brandViewSource.contains("maxPixelSize: 540")
              && brandViewSource.contains(".frame(width: width, height: height)")
              && brandViewSource.contains("Text(title)")
              && brandViewSource.contains(".accessibilityLabel(Text(title))"),
              "The shared logo uses the same cache, local appearance, exact names and stable fallback geometry")
        check(brandViewSource.contains(".renderingMode(.original)")
              && !brandViewSource.contains(".template")
              && !brandViewSource.contains(".glassForeground(")
              && !brandViewSource.contains(".backdropForeground(")
              && brandViewSource.contains("StudioLogoRaster.prepare(cgImage, darkBackground: darkBackground, protection: protection)")
              && brandViewSource.contains("protection: .forBrand(brand)")
              && brandViewSource.contains("VariantKey(darkBackground: darkBackground, protection: protection)")
              && brandViewSource.contains("presentation(.loaded, image: rendered)")
              && brandViewSource.contains("presentation(.unavailable)")
              && brandViewSource.contains(".detailLogoLoading(true)")
              && !brandViewSource.contains("detailCaption")
              && !brandViewSource.contains("glassEffect("),
              "Every shared brand surface uses actual RGB/alpha, the movie loading treatment and one title or logo, never duplicate captions")
        let presentationSource = try String(contentsOfFile: "sloosh/Sources/UI/Shared/StudioBrandLogoPresentation.swift", encoding: .utf8)
        check(presentationSource.contains("CatalogFallbackLogoTitle(title: title, isOverlay: false, centersInk: centersInk)")
              && presentationSource.contains("if phase == .loaded")
              && searchViewSource.contains(".glassEffect(.regular.interactive(), in: Capsule())"),
              "Search and details retain the actual film wordmark renderer; unrelated interactive capsule controls remain")
        let catalogViewSource = try String(contentsOfFile: "sloosh/Sources/UI/Details/StudioCatalogView.swift", encoding: .utf8)
        check(catalogViewSource.contains("StudioBrandArtwork(brand: brand, title: studioName, maxWidth: 172, maxHeight: 30)")
              && catalogViewSource.contains(".frame(height: 32)"),
              "Existing catalog toolbar keeps its exact logo slot and uses the shared title fallback")
        let detailViewSource = try String(contentsOfFile: "sloosh/Sources/UI/Details/DetailsView.swift", encoding: .utf8)
        check(detailViewSource.contains("StudioBrandReference.detailLinks(")
              && detailViewSource.contains("StudioBrandDetailLabel(brand: link.brand, title: link.title)")
              && detailViewSource.contains("StudioBrandRelatedLabel(brand: brand, title: label)")
              && detailViewSource.contains("GridItem(.adaptive(minimum: min(brandCellWidth, 168))")
              && brandViewSource.contains(".frame(height: max(44, artworkHeight))")
              && brandViewSource.contains("maxWidth: 92, maxHeight: 21"),
              "Details use compact logo-only grid links and a small inline related-studio logo with tappable attribution names")
        guard let infoRange = detailViewSource.range(of: "private struct DetailsInfoSection: View"),
              let genreStart = detailViewSource.range(of: "if !genres.isEmpty {", range: infoRange.upperBound..<detailViewSource.endIndex),
              let genreEnd = detailViewSource.range(of: "let brandLinks = StudioBrandReference.detailLinks(", range: genreStart.upperBound..<detailViewSource.endIndex) else {
            fatalError("Missing real details genre row")
        }
        let detailGenreSource = String(detailViewSource[genreStart.lowerBound..<genreEnd.lowerBound])
        check(detailGenreSource.contains("CatalogGenreDiscovery.wordmark(for: genre)") &&
              detailGenreSource.contains("CatalogGenreDiscovery.presentationTitle(for: genre)") &&
              detailGenreSource.contains("GenreCatalogView(genre: genre, mediaType: details.type)") &&
              detailGenreSource.contains("GenreWordmark(title: title, category: category,") &&
              detailGenreSource.contains("GridItem(.adaptive(minimum: genreTileWidth)") &&
              detailGenreSource.contains(".frame(height: genreTileHeight)") &&
              detailGenreSource.contains(".contentShape(Rectangle())") &&
              detailGenreSource.contains(".accessibilityLabel(Text(title))") &&
              !detailGenreSource.contains(".glassEffect("),
              "Real portrait and landscape detail genre links use bare wordmarks, exact routes, adaptive full hit areas and accessibility names")
        let tierPickerSource = try String(contentsOfFile: "sloosh/Sources/UI/TierLists/TierItemPickerSheet.swift", encoding: .utf8)
        check(tierPickerSource.contains("StudioBrand.logosByCollectionID(sections)")
              && tierPickerSource.contains("StudioBrandArtwork(brand: brand, title: studio.name, maxWidth: 160, maxHeight: 28")
              && tierPickerSource.contains("StudioBrandWordmark(brand: brand, title: studio.name"),
              "Only typed studio and network collections in the tier picker receive shared title-or-logo artwork")
        let filterSheetSource = try String(contentsOfFile: "sloosh/Sources/UI/Search/SearchFilterSheet.swift", encoding: .utf8)
        check(!filterSheetSource.contains("Button(\"Отмена\")") && !filterSheetSource.contains("pickerStyle(.segmented)"), "Filter sheet uses custom non-truncating type selector and avoids redundant cancel footer")
        let source = try String(contentsOfFile: "sloosh/Sources/Data/Repositories/MoviesRepository.swift", encoding: .utf8)
        check(!source.contains("filteredResults = rawResults") && !source.contains("filteredResults = studioItems"), "Repository never restores unfiltered data when filters eliminate a page")
        let homeSource = try String(contentsOfFile: "sloosh/Sources/UI/Home/HomeView.swift", encoding: .utf8)
        check(homeSource.contains("if key.searchFilters.isEmpty, (cachedItems[key]"), "Home network recovery cannot show unfiltered cached shelves under selected filters")
        check(homeSource.contains("filter: key.filter, searchFilters: key.searchFilters"), "Home uses the captured filter snapshot instead of mutable selection state")
        try WordmarkPressTests.run(check)
        print("PASS: \(count) production catalog search policy/state/transport-contract checks")
    }
}
