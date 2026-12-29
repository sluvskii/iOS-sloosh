import Foundation
import SwiftUI
import CoreGraphics
import Metal

/// Executed by the existing macOS catalog-search check. The native component
/// is rendered with real transparent artwork; the actual Metal helper is
/// exercised on a GPU when the runner exposes one.
enum WordmarkPressTests {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) throws {
        var motion = WordmarkPressMotion()
        check(!motion.needsTimeline && motion.sample(at: 10) == .idle, "Idle wordmark has no animation or transform")
        motion.setPressed(true, at: 10)
        let first = motion.sample(at: 10)
        let shortTap = motion.sample(at: 10.035)
        let hold = motion.sample(at: 10.4)
        check(first == .initialContact && first.amount >= 0.55 && first.pose > 0,
              "Even the first frame of a quick native tap has visible light and a nonzero pose")
        check(motion.needsTimeline && shortTap.amount > first.amount && shortTap.amount < 1 &&
              hold.amount == 1 && hold.elapsed > shortTap.elapsed && hold.scaleX > 1 && hold.scaleY < 1 &&
              abs(hold.rotationDegrees) > 2.5 && hold.offsetY > 1.8 && hold.flex > 0.9,
              "Holding uses a moving ink flex, tilt and vertical response, not ordinary scale/dim")
        motion.setPressed(false, at: 11)
        guard let firstDeadline = motion.releaseDeadline else { fatalError("Missing finite release") }
        let releaseStart = motion.sample(at: 11)
        let releaseMiddle = motion.sample(at: 11.12)
        check(releaseMiddle.elapsed > releaseStart.elapsed && releaseMiddle.amount > 0 &&
              releaseMiddle.amount < releaseStart.amount && releaseMiddle.pose < -0.07 &&
              releaseMiddle.offsetY < 0 && releaseMiddle.scaleX < 1,
              "Release continues the light briefly and physically springs past neutral")
        check(motion.sample(at: 11.3) == .idle, "No lingering animation after the short release window")
        motion.setPressed(true, at: 11.12)
        let rapidRepress = motion.sample(at: 11.12)
        check(rapidRepress == releaseMiddle, "Rapid re-press continues from visible sheen and pose instead of flashing")
        motion.finishRelease(deadline: firstDeadline)
        check(motion.needsTimeline && motion.releaseDeadline == nil, "An old release task cannot stop the next press")
        motion.setPressed(false, at: 11.3)
        guard let deadline = motion.releaseDeadline else { fatalError("Missing second release") }
        motion.finishRelease(deadline: deadline)
        check(!motion.needsTimeline && motion.sample(at: 12) == .idle, "Completed release fully stops the clock")
        motion.setPressed(true, at: 13)
        motion.setPressed(false, at: 13.005)
        check(motion.needsTimeline && motion.sample(at: 13.006).amount > 0.55,
              "Even a 5ms contact has a finite visible release, if the native control remains on screen")
        motion.reset()
        check(!motion.needsTimeline, "Disappearing or inactive wordmark can cancel the effect immediately")

        // The same contact tracking used by the real UIKit observer may not
        // hold a visual press after a scroll, movement or cancellation.
        var touch = WordmarkContactTracking()
        touch.begin(at: CGPoint(x: 10, y: 20))
        check(touch.isDown, "Physical contact starts feedback immediately")
        touch.move(to: CGPoint(x: 14, y: 25))
        check(touch.isDown, "Normal small finger movement is still a hold")
        touch.move(to: CGPoint(x: 17, y: 27))
        check(!touch.isDown, "Diagonal drag outside tap slop cancels contact")
        touch.move(to: CGPoint(x: 10, y: 20))
        check(!touch.isDown, "A cancelled scroll cannot re-arm a visual press")
        touch.begin(at: .zero)
        touch.end()
        check(!touch.isDown, "Lift or system cancellation clears contact")
        for flags in 0..<32 {
            let permits = WordmarkPressMotion.allowsMotion(
                reduceMotion: flags & 1 != 0, increasedContrast: flags & 2 != 0,
                reduceTransparency: flags & 4 != 0, accessibilityType: flags & 8 != 0, lowPower: flags & 16 != 0
            )
            check(permits == (flags == 0), "Accessibility and Low Power Mode suppress moving ink")
        }

        // Real transparent image, intentionally including colored pixels and
        // holes. No artwork is synthesized by the button style itself.
        var rgba = [UInt8](repeating: 0, count: 32 * 16 * 4)
        for y in 4..<12 {
            for x in 4..<28 where !(12..<20).contains(x) {
                let i = (y * 32 + x) * 4
                rgba[i] = 220; rgba[i+1] = 50; rgba[i+2] = 30; rgba[i+3] = 255
            }
        }
        guard let image = StudioLogoRaster.makeImage(rgba, width: 32, height: 16) else {
            fatalError("Could not build transparent wordmark fixture")
        }
        let artwork = Image(decorative: image, scale: 1)
        func render<V: View>(_ view: V, state: Bool?, reduce: Bool, active: Bool = true) -> (CGImage, [UInt8]) {
            let renderer = ImageRenderer(content: view
                .environment(\.wordmarkPressState, state)
                .environment(\.wordmarkPressReducedMotionOverride, reduce ? true : nil)
                .environment(\.dynamicTypeSize, .large)
                .environment(\.scenePhase, active ? .active : .inactive))
            renderer.scale = 1
            guard let rendered = renderer.cgImage else { fatalError("Wordmark press fixture did not render") }
            guard let pixels = StudioLogoRaster.pixels(rendered, width: rendered.width, height: rendered.height) else {
                fatalError("Could not inspect wordmark press pixels")
            }
            return (rendered, pixels)
        }
        let genre = GenreWordmark(title: "Боевик", width: 80, height: 40, artwork: artwork)
        let passive = render(genre, state: nil, reduce: false)
        let nativeButton = Button(action: {}) {
            genre.frame(width: 92, height: 50).contentShape(Rectangle())
        }
        .buttonStyle(.wordmarkPress)
        let nativeIdle = render(nativeButton, state: nil, reduce: false)
        let plainArt = render(genre.frame(width: 92, height: 50), state: nil, reduce: false)
        check(nativeIdle.0.width == 92 && nativeIdle.0.height == 50 && nativeIdle.1 == plainArt.1,
              "The actual native ButtonStyle entry point retains the full transparent hit envelope at rest")
        let idle = render(genre, state: false, reduce: false)
        let accessiblePressed = render(genre, state: true, reduce: true)
        let inactive = render(genre, state: true, reduce: true, active: false)
        check(passive.0.width == 80 && passive.0.height == 40 &&
              idle.0.width == passive.0.width && accessiblePressed.0.height == passive.0.height,
              "Wordmark renderer has the same layout in passive, idle and accessible pressed states")
        check(passive.1 == idle.1 && inactive.1 == passive.1,
              "Idle and inactive wordmarks render unchanged, without a plate or color effect")
        var reducedDimmed = 0, opacityDeviations = 0, newInk = 0
        for i in stride(from: 0, to: passive.1.count, by: 4) {
            let old = passive.1[i+3], new = accessiblePressed.1[i+3]
            if old > 245 && new > 180 && new < old { reducedDimmed += 1 }
            if old > 8 && abs(Double(new) - 0.86 * Double(old)) > 2.5 { opacityDeviations += 1 }
            if old == 0 && new != 0 { newInk += 1 }
        }
        check(reducedDimmed > 30 && newInk == 0 && opacityDeviations < 8,
              "Reduce Motion uses a stationary ink-only response, no scaling, no newly painted pixels")

        let brand = StudioBrandLogoPresentation(title: "Fixture", phase: .loaded, maxWidth: 80, height: 40) {
            artwork.resizable().scaledToFit()
        }
        let brandIdle = render(brand, state: false, reduce: true)
        let brandPressed = render(brand, state: true, reduce: true)
        check(brandIdle.1 != brandPressed.1 && brandIdle.0.width == brandPressed.0.width &&
              brandIdle.0.height == brandPressed.0.height,
              "Loaded studio artwork consumes the same press environment at unchanged size")
        let loading = StudioBrandLogoPresentation(title: "Columbia Pictures", phase: .loading, maxWidth: 80, height: 40) {
            artwork
        }
        check(render(loading, state: false, reduce: true).1 == render(loading, state: true, reduce: true).1,
              "The existing studio loading wordmark is never given a second pressed shader")

        let path = "sloosh/Sources/UI/Shared/WordmarkPressStyle.swift"
        let style = try String(contentsOfFile: path, encoding: .utf8)
        check(style.contains("configuration.isPressed") &&
              style.contains("touching || configuration.isPressed") &&
              style.contains(".gesture(WordmarkTouchObserver(isEnabled: active)") &&
              style.contains("if active { touching = isDown }") &&
              style.contains("paused: !shouldTick") && style.contains("isEnabled: amount > 0.001") &&
              style.contains("ink.distortionEffect(") && style.contains(".rotationEffect(.degrees(sample.rotationDegrees))") &&
              style.contains(".offset(y: sample.offsetY)") &&
              style.contains("motion.reset()") && style.contains(".task(id: motion.releaseDeadline)") &&
              !style.contains("LongPressGesture(") && !style.contains("DragGesture(") &&
              style.components(separatedBy: ".gesture(").count == 2 &&
              !style.contains(".simultaneousGesture("),
              "Native touch feedback, actual deformation/pose, finite release and disabled idle shader are part of production")
        let observer = try String(contentsOfFile: "sloosh/Sources/UI/Shared/WordmarkTouchObserver.swift", encoding: .utf8)
        check(observer.contains("UIGestureRecognizerRepresentable") &&
              observer.contains("override func touchesBegan") && observer.contains("override func touchesMoved") &&
              observer.contains("override func touchesEnded") && observer.contains("override func touchesCancelled") &&
              observer.contains("cancelsTouchesInView = false") && observer.contains("delaysTouchesBegan = false") &&
              observer.contains("delaysTouchesEnded = false") && observer.contains("state = .failed") &&
              observer.contains("if recognizer.isEnabled != isEnabled") &&
              observer.components(separatedBy: "recognizer.isEnabled = isEnabled").count == 3 &&
              observer.contains("canPrevent(") && observer.contains("canBePrevented(by") &&
              !observer.contains("state = .recognized") && !observer.contains("state = .began") &&
              !observer.contains("state = .ended"),
              "Contact observer cannot recognize, delay, or activate a native navigation/scroll gesture")
        let search = try String(contentsOfFile: "sloosh/Sources/UI/Search/SearchView.swift", encoding: .utf8)
        let details = try String(contentsOfFile: "sloosh/Sources/UI/Details/DetailsView.swift", encoding: .utf8)
        let picker = try String(contentsOfFile: "sloosh/Sources/UI/TierLists/TierItemPickerSheet.swift", encoding: .utf8)
        let genreCatalog = try String(contentsOfFile: "sloosh/Sources/UI/Details/GenreCatalogView.swift", encoding: .utf8)
        let studioCatalog = try String(contentsOfFile: "sloosh/Sources/UI/Details/StudioCatalogView.swift", encoding: .utf8)
        check(search.components(separatedBy: ".buttonStyle(.wordmarkPress)").count == 3 &&
              details.components(separatedBy: ".buttonStyle(.wordmarkPress)").count == 4 &&
              picker.contains("if studioLogos[studio.id] != nil {") && picker.contains(".buttonStyle(.wordmarkPress)") &&
              !genreCatalog.contains(".buttonStyle(.wordmarkPress)") && !studioCatalog.contains(".buttonStyle(.wordmarkPress)"),
              "Every tappable discovery/detail/related or picker logo opts in; passive headers do not animate")

        try verifyMetal(check)
    }

    /// Probe the actual production helper, not a separately implemented CPU
    /// approximation. macOS runners without a Metal device retain all state,
    /// rendered static and source checks, and Xcode still compiles the shader.
    private static func verifyMetal(_ check: (Bool, String) -> Void) throws {
        let file = "sloosh/Sources/UI/PosterPulse.metal"
        let source = try String(contentsOfFile: file, encoding: .utf8)
        guard let latticeStart = source.range(of: "static inline float2 posterLattice("),
              let latticeEnd = source.range(of: "// Advect the lattice", range: latticeStart.upperBound..<source.endIndex),
              let inkStart = source.range(of: "static inline half4 wordmarkPressInk("),
              let inkEnd = source.range(of: "[[ stitchable ]] half4 wordmarkPressWave(", range: inkStart.upperBound..<source.endIndex) else {
            fatalError("Wordmark press must reuse the actual poster lattice and exported stitchable shader")
        }
        let lattice = String(source[latticeStart.lowerBound..<latticeEnd.lowerBound])
        let ink = String(source[inkStart.lowerBound..<inkEnd.lowerBound])
        check(ink.contains("posterLattice(") && ink.contains("color.a <= 0.001h") &&
              ink.contains("amount <= 0.0) return color") && ink.contains("* alpha), color.a);") &&
              source[inkEnd.lowerBound...].contains("return wordmarkPressInk(position, color, size, time, amount);") &&
              source[inkEnd.lowerBound...].contains("return wordmarkPressFlexPosition(position, size, time, pose);") &&
              ink.contains("mix(ink, highlight, strength * sheen)") && !ink.contains("float3 base ="),
              "Shader shares the actual poster lattice, preserves source alpha and does not globally dim logo ink")
        guard let device = MTLCreateSystemDefaultDevice() else {
            print("Wordmark press: GPU probe unavailable on this runner; motion, rendered accessible states and shader contract checked")
            return
        }
        // Compile the actual helper and its existing lattice as ordinary
        // Metal functions, then call them with exact premultiplied fixtures.
        let kernel = """
        kernel void wordmarkPressProbe(device float4 *output [[buffer(0)]], uint index [[thread_position_in_grid]]) {
            if (index >= 9216) return;
            if (index >= 7680) {
                uint offset = index - 7680;
                uint sampleIndex = offset % 512;
                uint frame = offset / 512;
                float2 position = float2(float(sampleIndex % 32) * 128.0 / 31.0,
                                         float(sampleIndex / 32) * 48.0 / 15.0);
                float pose = frame == 0 ? 0.0 : (frame == 1 ? 1.0 : -0.35);
                float2 flexed = wordmarkPressFlexPosition(position, float2(128,48),
                                                         frame == 1 ? 0.12 : 0.8, pose);
                output[index] = float4(flexed, position);
                return;
            }
            uint pixel = index % 512;
            uint inkKind = (index / 512) % 5;
            uint frame = index / 2560;
            half4 color;
            switch (inkKind) {
                case 0: color = half4(0); break;
                case 1: color = half4(0,0,0,1); break;
                case 2: color = half4(1,1,1,1); break;
                case 3: color = half4(0.875h,0.125h,0.0625h,1); break;
                default: color = half4(0.25h,0.125h,0.0625h,0.5h); break;
            }
            float2 position = float2((float(pixel % 32) + 0.5) * 4.0, (float(pixel / 32) + 0.5) * 3.0);
            float time = frame == 1 ? 0.0 : 0.72;
            float amount = frame == 0 ? 0.0 : (frame == 1 ? 0.58 : 1.0);
            output[index] = float4(wordmarkPressInk(position, color, float2(128,48), time, amount));
        }
        """
        let library = try device.makeLibrary(source: "#include <metal_stdlib>\nusing namespace metal;\n" + lattice + ink + kernel,
                                             options: nil)
        guard let function = library.makeFunction(name: "wordmarkPressProbe"),
              let queue = device.makeCommandQueue() else { fatalError("Could not create Metal wordmark test") }
        let pipeline = try device.makeComputePipelineState(function: function)
        let count = 9216
        guard let buffer = device.makeBuffer(length: count * MemoryLayout<SIMD4<Float>>.stride,
                                              options: .storageModeShared),
              let command = queue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder() else { fatalError("Could not allocate wordmark GPU fixture") }
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: min(64, pipeline.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        check(command.status == .completed, "Production Metal wordmark ink helper executes successfully")
        let result = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
        let originals: [SIMD4<Float>] = [
            SIMD4<Float>(repeating: 0), SIMD4<Float>(0,0,0,1), SIMD4<Float>(1,1,1,1),
            SIMD4<Float>(0.875,0.125,0.0625,1), SIMD4<Float>(0.25,0.125,0.0625,0.5)
        ]
        var maxBlack: Float = 0, firstPearl = 0, whitePearl = 0, unchangedWhite = 0, moved = 0
        for kind in 0..<5 {
            for pixel in 0..<512 {
                let original = originals[kind]
                check(result[kind * 512 + pixel] == original, "GPU rest returns exact original premultiplied pixels")
                let a = result[2560 + kind * 512 + pixel]
                let b = result[5120 + kind * 512 + pixel]
                check(a.w == original.w && b.w == original.w &&
                      a.x >= 0 && a.y >= 0 && a.z >= 0 && a.x <= a.w && a.y <= a.w && a.z <= a.w,
                      "GPU crest cannot invent alpha or leave valid premultiplied color bounds")
                if kind == 0 { check(a == .zero && b == .zero, "Transparent gaps remain exactly clear") }
                if kind == 1 { maxBlack = max(maxBlack, a.x, b.x) }
                if kind == 2 {
                    if a.y - min(a.x, a.z) > 0.085 { firstPearl += 1 }
                    if b.y - min(b.x, b.z) > 0.12 { whitePearl += 1 }
                    if b == original { unchangedWhite += 1 }
                }
                if kind == 3 { check(a.x > a.y && a.y > a.z && b.x > b.y && b.y > b.z, "Colored brand retains its hue ordering") }
                if abs(a.x - b.x) > 0.04 { moved += 1 }
            }
        }
        check(maxBlack > 0.22 && maxBlack < 0.48 && firstPearl > 35 && whitePearl > 50 &&
              unchangedWhite > 35 && moved > 50,
              "Actual GPU has a visible first-frame pearlescent front in white and black ink, leaves distant ink unchanged")

        var flexedVertices = 0, reboundVertices = 0
        for pixel in 0..<512 {
            let resting = result[7680 + pixel]
            let bent = result[8192 + pixel]
            let rebound = result[8704 + pixel]
            check(abs(resting.x - resting.z) < 0.001 && abs(resting.y - resting.w) < 0.001,
                  "Idle Metal geometry is exactly undistorted")
            let dx = bent.x - bent.z, dy = bent.y - bent.w
            let rx = rebound.x - rebound.z, ry = rebound.y - rebound.w
            check(abs(dx) <= 3 && abs(dy) <= 3 && abs(rx) <= 3 && abs(ry) <= 3,
                  "Shape flex stays inside the declared sampling offset")
            if pixel % 32 == 0 || pixel % 32 == 31 || pixel / 32 == 0 || pixel / 32 == 15 {
                check(abs(dx) < 0.005 && abs(dy) < 0.005 && abs(rx) < 0.005 && abs(ry) < 0.005,
                      "The ink's slot edges stay fixed; deformation cannot clip letters")
            }
            if abs(dx) > 0.5 || abs(dy) > 0.5 { flexedVertices += 1 }
            if abs(rx) > 0.18 || abs(ry) > 0.18 { reboundVertices += 1 }
        }
        check(flexedVertices > 100 && reboundVertices > 80,
              "Actual Metal geometry visibly flexes independently of color during press and rebound")

    }
}
