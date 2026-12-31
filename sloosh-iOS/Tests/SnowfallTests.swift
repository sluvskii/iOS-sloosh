import Foundation
#if canImport(Metal)
import Metal
#endif

enum SnowfallTests {
    static func run(_ check: (Bool, String) -> Void) throws {
        let start = 100.0
        var motion = SnowfallScrollMotion()
        check(motion.displacement(at: start) == .zero, "Snow starts without parallax")
        motion.receive(delta: CGPoint(x: 24, y: -30), at: start)
        let first = motion.displacement(at: start)
        check(abs(first.x - 1.2) < 0.001 && abs(first.y + 2.1) < 0.001, "Scroll produces only a small signed displacement")
        let decayed = motion.displacement(at: start + SnowfallScrollMotion.decayTime)
        check(abs(decayed.x - first.x * exp(-1.0)) < 0.001 && abs(decayed.y - first.y * exp(-1.0)) < 0.001,
              "Analytic scroll reaction settles smoothly at any frame rate")
        check(abs(motion.displacement(at: start + 5).y) < 0.001, "Scroll offset returns to rest without a timer")
        let beforeInvalid = motion
        motion.receive(delta: CGPoint(x: CGFloat.nan, y: 1), at: start + 1)
        motion.receive(delta: .zero, at: Double.infinity)
        motion.receive(delta: CGPoint(x: 2, y: 3), at: start - 1)
        check(motion == beforeInvalid, "Nonfinite and out-of-order gesture samples cannot corrupt snow")
        for _ in 0..<100 {
            motion.receive(delta: CGPoint(x: 100_000, y: -100_000), at: start + 1)
        }
        let bounded = motion.displacement(at: start + 1)
        check(abs(bounded.x) <= SnowfallScrollMotion.maxHorizontal && abs(bounded.y) <= SnowfallScrollMotion.maxVertical,
              "Fast or discontinuous scroll cannot cause excessive screen displacement")
        motion.receive(delta: CGPoint(x: -36, y: 36), at: start + 1)
        let reversed = motion.displacement(at: start + 1)
        check(reversed.x < bounded.x && reversed.y > bounded.y, "Changing direction reverses the response without snapping")
        motion.reset()
        check(motion.displacement(at: start + 2) == .zero, "A new scene or disabled observer immediately clears scroll motion")
        check(SnowfallPolicy.frameIntervalSeconds == 1.0 / 30.0, "Snow retains its bounded 30 Hz redraw budget")

        let source = try String(contentsOfFile: "sloosh/Sources/UI/Snowfall.metal", encoding: .utf8)
        check(source.contains("snowCrystalInk(") && source.contains("snowSegmentDistanceSquared(") &&
              source.contains("0.577350269") && source.contains("radius * 0.29") &&
              source.contains("radius * 0.18") && !source.contains("float halo") &&
              source.contains("dot(delta, delta) > coverageRadius"),
              "Snow uses folded six-arm branching geometry and an early coverage rejection, not blurred discs")
        let observer = try String(contentsOfFile: "sloosh/Sources/UI/Shared/SnowfallScrollObserver.swift", encoding: .utf8)
        check(observer.contains("scroll.panGestureRecognizer.state") &&
              observer.contains("cancelsTouchesInView = false") &&
              observer.contains("delaysTouchesBegan = false") &&
              observer.contains("delaysTouchesEnded = false") &&
              observer.contains("state = .failed") &&
              !observer.contains("state = .began") &&
              !observer.contains("state = .recognized") &&
              !observer.contains("state = .changed") &&
              observer.contains("canPrevent(") && observer.contains("canBePrevented(by") &&
              !observer.contains("addTarget(") && !observer.contains(".observe("),
              "Scroll observation never recognizes, prevents or modifies the native pan, and uses no KVO or added scroll targets")
        check(observer.contains("SnowfallPolicy.isAnimationPaused(") &&
              observer.contains("motion.reset()") &&
              !observer.contains("@Published") && !observer.contains("ObservableObject"),
              "Passive observer respects energy/accessibility/video policy and does not publish drag frames to the app")
        let overlay = try String(contentsOfFile: "sloosh/Sources/UI/Shared/SnowfallOverlayView.swift", encoding: .utf8)
        check(overlay.contains(".float2(parallax)") && overlay.contains(".allowsHitTesting(false)") &&
              overlay.contains(".accessibilityHidden(true)") &&
              overlay.contains("paused: isPaused"),
              "Existing noninteractive overlay and paused timeline apply bounded scroll motion")
        let root = try String(contentsOfFile: "sloosh/Sources/UI/Home/ContentView.swift", encoding: .utf8)
        check(root.contains("SnowfallScrollReaction(") && root.contains("scrollMotion: snowfallMotion") &&
              root.contains("snowfallMotion.reset()"),
              "The native tab hierarchy and the existing snow overlay share diffuse scroll motion")
        #if canImport(Metal)
        try verifyCrystalShader(source, check)
        #else
        print("Snowflake GPU probe requires Metal; pure motion and shader contracts verified")
        #endif
    }

    #if canImport(Metal)
    private static func verifyCrystalShader(_ source: String, _ check: (Bool, String) -> Void) throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            print("Snowflake GPU probe unavailable on this runner; motion and shader contract checked")
            return
        }
        guard let end = source.range(of: "[[ stitchable ]] half4 winterSnowfall(") else {
            fatalError("Missing real snowflake shader entry point")
        }
        let helpers = String(source[..<end.lowerBound])
        let kernel = """
        kernel void snowCrystalProbe(device float4 *output [[buffer(0)]], uint index [[thread_position_in_grid]]) {
            if (index >= 4128) return;
            if (index < 32) {
                float radius = 8.0;
                float2 probe;
                float detail = 1.0;
                if (index < 6) {
                    float armAngle = float(index) * 1.047197551;
                    probe = float2(sin(armAngle), cos(armAngle)) * radius * 0.92;
                } else if (index < 12) {
                    float gapAngle = (float(index - 6) + 0.5) * 1.047197551;
                    probe = float2(sin(gapAngle), cos(gapAngle)) * radius * 0.91;
                } else if (index < 18) {
                    float armAngle = float(index - 12) * 1.047197551;
                    float2 tip = radius * float2(0.29, 0.70);
                    probe = float2(cos(armAngle) * tip.x + sin(armAngle) * tip.y,
                                   -sin(armAngle) * tip.x + cos(armAngle) * tip.y);
                } else if (index == 18 || index == 19) {
                    probe = radius * float2(0.18, 0.88);
                    detail = index == 18 ? 1.0 : 0.0;
                } else {
                    probe = radius * float2(0.0, 1.3);
                }
                output[index] = float4(snowCrystalInk(probe, radius, 0.0, detail));
                return;
            }
            uint pixel = index - 32;
            float2 position = float2(float(pixel % 64), float(pixel / 64)) * 3.0 + 1.0;
            float2 shift = float2(6.0, -13.0);
            float still = snowLayer(position, 4.0, float2(0), 0.56, 64.0, 23.0, 3.5, 0.11, 0.32, 5.2, 7.3, 1.0, 0.68, 2.7);
            float shifted = snowLayer(position, 4.0, shift, 0.56, 64.0, 23.0, 3.5, 0.11, 0.32, 5.2, 7.3, 1.0, 0.68, 2.7);
            float expected = snowLayer(position - shift * 0.56, 4.0, float2(0), 0.56, 64.0, 23.0, 3.5, 0.11, 0.32, 5.2, 7.3, 1.0, 0.68, 2.7);
            float later = snowLayer(position, 4.5, float2(0), 0.56, 64.0, 23.0, 3.5, 0.11, 0.32, 5.2, 7.3, 1.0, 0.68, 2.7);
            output[index] = float4(still, shifted, expected, later);
        }
        """
        let library = try device.makeLibrary(source: helpers + kernel, options: nil)
        guard let function = library.makeFunction(name: "snowCrystalProbe"),
              let queue = device.makeCommandQueue() else { fatalError("Could not create Metal snow fixture") }
        let pipeline = try device.makeComputePipelineState(function: function)
        let count = 4128
        guard let buffer = device.makeBuffer(length: count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let command = queue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder() else { fatalError("Could not allocate snow GPU fixture") }
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: min(64, pipeline.maxTotalThreadsPerThreadgroup), height: 1, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        check(command.status == .completed, "Production Metal crystal geometry executes")
        let pixels = buffer.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
        check((0..<6).allSatisfy { pixels[$0].x > 0.95 }, "All six actual snowflake arm tips contain opaque ink")
        check((6..<12).allSatisfy { pixels[$0].x < 0.02 }, "Each gap between arms remains transparent")
        check((12..<18).allSatisfy { pixels[$0].x > 0.95 }, "Every arm carries a visible mirrored branch")
        check(pixels[18].x > 0.95 && pixels[19].x < 0.02, "Near crystals have additional fine branches")
        check((20..<32).allSatisfy { pixels[$0].x < 0.02 }, "No diffuse halo surrounds the crystal")
        var translated = 0, falling = 0, visible = 0
        for index in 32..<count {
            let p = pixels[index]
            check(p.x >= 0 && p.x <= 1 && p.y >= 0 && p.y <= 1 &&
                  abs(p.y - p.z) < 0.002, "Parallax moves the actual crystal field without modifying its shape")
            if p.x > 0.02 { visible += 1 }
            if abs(p.x - p.y) > 0.02 { translated += 1 }
            if abs(p.x - p.w) > 0.02 { falling += 1 }
        }
        check(visible > 5 && translated > 10 && falling > 10, "Sparse actual flakes visibly fall and react to scroll")
    }
    #endif
}
