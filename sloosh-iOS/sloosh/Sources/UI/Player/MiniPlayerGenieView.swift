import SwiftUI
import MetalKit
import AVFoundation
import CoreVideo

// MARK: - Uniform-буфер (1:1 побайтово совпадает с GenieUniforms в MiniPlayerGenie.metal)

private struct MiniPlayerGenieUniforms {
    var uvRect: SIMD4<Float>
    var viewportSize: SIMD2<Float>
    var cardCenter: SIMD2<Float>
    var cardSize: SIMD2<Float>
    var sinkPos: SIMD2<Float>
    var topInertiaOffset: SIMD2<Float>
    var cornerRadius: Float
    var curveProgress: Float
    var slideProgress: Float
    var globalScale: Float
    var sinkWidth: Float
    var alpha: Float
    var hasTexture: Float
    var isTopSink: Float
}

private struct MiniPlayerMeshVertex {
    var gridUV: SIMD2<Float>
}

// MARK: - 120Hz Физический контроллер и координатор Metal Genie

@MainActor
final class MiniPlayerGenieDirector: ObservableObject {
    enum Mode {
        case idle
        case trackingDrag
        case suctionClose
        case springReturn
    }

    @Published private(set) var isMetalVisible: Bool = false

    private(set) var mode: Mode = .idle

    // Параметры текущей геометрии (points)
    fileprivate var viewportSize: CGSize = .zero
    private(set) var cardCenter: CGPoint = .zero
    fileprivate var cardSize: CGSize = CGSize(width: 228, height: 128)
    fileprivate var cornerRadius: CGFloat = 18
    fileprivate var sinkPos: CGPoint = .zero
    fileprivate var isTopSink: Bool = false

    // Плавные анимируемые состояния воронки
    private(set) var curveProgress: CGFloat = 0
    private(set) var slideProgress: CGFloat = 0
    fileprivate var globalScale: CGFloat = 1
    fileprivate var alpha: CGFloat = 1
    fileprivate var topInertiaOffset: CGPoint = .zero

    // Цели для интерактивного режима
    private var targetCurve: CGFloat = 0
    private var targetSlide: CGFloat = 0
    private var targetScale: CGFloat = 1
    private var targetInertia: CGPoint = .zero

    // Физика броска / возврата
    private var cardVelocity: CGPoint = .zero
    private var inertiaVelocity: CGPoint = .zero
    private var returnTargetCenter: CGPoint = .zero
    private var suctionStartSlide: CGFloat = 0
    private var suctionStartTime: CFTimeInterval = 0
    private var suctionDuration: TimeInterval = 0.36
    private var completionHandler: (() -> Void)?

    // Связь с рендерером и источником видеокадров
    fileprivate weak var viewModel: PlayerViewModel?
    fileprivate weak var renderer: MiniPlayerGenieRenderer?
    private weak var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var frameConfirmed = false
    private var untexturedWaitTicks = 0

    deinit {
        displayLink?.invalidate()
    }

    // MARK: Публичное управление жизненным циклом

    func activateApproachIfNeeded(
        vm: PlayerViewModel,
        viewportSize: CGSize,
        cardCenter: CGPoint,
        cardSize: CGSize,
        cornerRadius: CGFloat,
        sinkPos: CGPoint,
        velocity: CGSize
    ) {
        self.viewModel = vm
        self.viewportSize = viewportSize
        self.cardSize = cardSize
        self.cornerRadius = cornerRadius
        self.sinkPos = sinkPos
        self.isTopSink = false

        if mode == .idle {
            self.cardCenter = cardCenter
            self.curveProgress = 0
            self.slideProgress = 0
            self.globalScale = 1
            self.alpha = 1
            self.topInertiaOffset = .zero
            self.frameConfirmed = false
            self.untexturedWaitTicks = 0
        }

        mode = .trackingDrag
        updateDrag(cardCenter: cardCenter, cardSize: cardSize, cornerRadius: cornerRadius, sinkPos: sinkPos, velocity: velocity)
        ensureDisplayLinkRunning()
    }

    func updateDrag(
        cardCenter: CGPoint,
        cardSize: CGSize,
        cornerRadius: CGFloat,
        sinkPos: CGPoint,
        velocity: CGSize
    ) {
        guard mode == .trackingDrag else { return }
        self.cardCenter = cardCenter
        self.cardSize = cardSize
        self.cornerRadius = cornerRadius
        self.sinkPos = sinkPos

        let d = hypot(cardCenter.x - sinkPos.x, cardCenter.y - sinkPos.y)
        let outer: CGFloat = 235
        let inner: CGFloat = 28
        let rawT = max(0, min(1, (outer - d) / (outer - inner)))
        // C² smoothstep: полное отсутствие резких порогов по мере приближения к крестику
        let p = rawT * rawT * rawT * (rawT * (rawT * 6 - 15) + 10)

        targetCurve = min(1.0, p * 1.35)
        targetSlide = p * 0.28
        targetScale = 1.0 - p * 0.22

        // Лёгкий инерционный хвост на широком крае при быстром перемещении рядом со сферой
        let clampVx = max(-1400, min(1400, velocity.width))
        let clampVy = max(-1400, min(1400, velocity.height))
        let tailFactor = 0.015 * targetCurve
        targetInertia = CGPoint(
            x: max(-26, min(26, -clampVx * tailFactor)),
            y: max(-20, min(20, -clampVy * tailFactor * 0.7))
        )
    }

    func beginSuctionClose(
        vm: PlayerViewModel,
        viewportSize: CGSize,
        cardCenter: CGPoint,
        cardSize: CGSize,
        cornerRadius: CGFloat,
        sinkPos: CGPoint,
        velocity: CGSize,
        isTopSink: Bool,
        duration: TimeInterval,
        completion: @escaping () -> Void
    ) {
        self.viewModel = vm
        self.viewportSize = viewportSize
        self.cardSize = cardSize
        self.cornerRadius = cornerRadius
        self.sinkPos = sinkPos
        self.isTopSink = isTopSink
        self.suctionDuration = max(0.22, duration)
        self.completionHandler = completion

        if mode == .idle {
            self.cardCenter = cardCenter
            self.curveProgress = 0
            self.slideProgress = 0
            self.globalScale = 1.0
            self.topInertiaOffset = .zero
            self.frameConfirmed = false
            self.untexturedWaitTicks = 0
        }

        // Сохраняем реальную скорость пальца: широкая часть миниатюры по инерции долетает по дуге в воронку
        let vx = max(-1600, min(1600, velocity.width))
        let vy = max(-1600, min(1600, velocity.height))
        self.cardVelocity = CGPoint(x: vx * 0.42, y: vy * 0.35)
        self.inertiaVelocity = CGPoint(x: vx * 0.28, y: vy * 0.22)
        self.suctionStartSlide = slideProgress
        self.suctionStartTime = CACurrentMediaTime()
        self.alpha = 1.0
        self.mode = .suctionClose
        ensureDisplayLinkRunning()
    }

    func beginSpringReturn(
        to targetCenter: CGPoint,
        velocity: CGSize,
        completion: @escaping () -> Void
    ) {
        guard mode == .trackingDrag else {
            completion()
            return
        }
        self.returnTargetCenter = targetCenter
        self.cardVelocity = CGPoint(
            x: max(-1800, min(1800, velocity.width)),
            y: max(-1800, min(1800, velocity.height))
        )
        self.completionHandler = completion
        self.mode = .springReturn
        ensureDisplayLinkRunning()
    }

    func stopImmediately() {
        displayLink?.invalidate()
        displayLink = nil
        mode = .idle
        completionHandler = nil
        frameConfirmed = false
        untexturedWaitTicks = 0
        alpha = 1
        curveProgress = 0
        slideProgress = 0
        globalScale = 1
        topInertiaOffset = .zero
        renderer?.mtkView?.isHidden = true
        renderer?.releaseCachedTexture()
        if isMetalVisible {
            isMetalVisible = false
        }
    }

    // MARK: 120Hz Дисплей-линк и шаг физики

    private func ensureDisplayLinkRunning() {
        if displayLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(handleDisplayLink(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            displayLink = link
            lastTimestamp = CACurrentMediaTime()
        }
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = min(1.0 / 30.0, max(1.0 / 240.0, now - lastTimestamp))
        lastTimestamp = now

        stepPhysics(dt: dt, now: now)
        renderer?.renderFrame(director: self)
    }

    fileprivate func shouldDeferUntexturedReveal() -> Bool {
        guard !frameConfirmed else { return false }
        untexturedWaitTicks += 1
        return untexturedWaitTicks <= 4
    }

    fileprivate func notifyFirstFrameReady() {
        guard !frameConfirmed else { return }
        frameConfirmed = true
        if mode != .idle && !isMetalVisible {
            isMetalVisible = true
        }
    }

    private func stepPhysics(dt: Double, now: CFTimeInterval) {
        let dtF = CGFloat(dt)

        switch mode {
        case .idle:
            return

        case .trackingDrag:
            // Мягкое экспоненциальное сглаживание на 120Hz — никакой ступенчатости при любом движении пальца
            let follow = 1.0 - exp(-22.0 * dtF)
            curveProgress += (targetCurve - curveProgress) * follow
            slideProgress += (targetSlide - slideProgress) * follow
            globalScale += (targetScale - globalScale) * follow
            topInertiaOffset.x += (targetInertia.x - topInertiaOffset.x) * follow
            topInertiaOffset.y += (targetInertia.y - topInertiaOffset.y) * follow
            alpha = 1.0

        case .suctionClose:
            let elapsed = now - suctionStartTime
            let u = min(1.0, max(0.0, elapsed / suctionDuration))
            // Ускорение затягивания внутрь: быстро складываются боковины в воронку и ускоряется поток
            let easedSlide = CGFloat(u * u * (2.2 - 1.2 * u))

            let curveFollow = 1.0 - exp(-28.0 * dtF)
            curveProgress += (1.0 - curveProgress) * curveFollow
            slideProgress = suctionStartSlide + (1.0 - suctionStartSlide) * easedSlide
            globalScale += (0.76 - globalScale) * (1.0 - exp(-12.0 * dtF))

            // Инерционный полёт верхнего края с вязким затуханием, затем стягивание в ось горлышка
            let dragDecay = exp(-6.8 * dtF)
            cardCenter.x += cardVelocity.x * dtF
            cardCenter.y += cardVelocity.y * dtF
            cardVelocity.x *= dragDecay
            cardVelocity.y *= dragDecay

            // Верхний хвост по инерции слегка загибается вперёд, затем распрямляется вдоль потока
            topInertiaOffset.x += inertiaVelocity.x * dtF
            topInertiaOffset.y += inertiaVelocity.y * dtF
            inertiaVelocity.x *= exp(-9.5 * dtF)
            inertiaVelocity.y *= exp(-9.5 * dtF)
            topInertiaOffset.x *= exp(-4.8 * dtF)
            topInertiaOffset.y *= exp(-4.8 * dtF)

            // Мягкое растворение в самом центре горлышка на последних 18%
            if u > 0.82 {
                let fadeU = (u - 0.82) / 0.18
                alpha = CGFloat(max(0.0, 1.0 - fadeU * fadeU))
            } else {
                alpha = 1.0
            }

            if u >= 1.0 {
                let finish = completionHandler
                stopImmediately()
                finish?()
            }

        case .springReturn:
            // Затухающая 2D-пружина обратно в выбранный угол с сохранением скорости броска
            let stiffness: CGFloat = 290.0
            let damping: CGFloat = 27.0

            let ax = (returnTargetCenter.x - cardCenter.x) * stiffness - cardVelocity.x * damping
            let ay = (returnTargetCenter.y - cardCenter.y) * stiffness - cardVelocity.y * damping
            cardVelocity.x += ax * dtF
            cardVelocity.y += ay * dtF
            cardCenter.x += cardVelocity.x * dtF
            cardCenter.y += cardVelocity.y * dtF

            let unwind = 1.0 - exp(-16.0 * dtF)
            curveProgress += (0.0 - curveProgress) * unwind
            slideProgress += (0.0 - slideProgress) * unwind
            globalScale += (1.0 - globalScale) * unwind
            topInertiaOffset.x *= exp(-18.0 * dtF)
            topInertiaOffset.y *= exp(-18.0 * dtF)
            alpha = 1.0

            let remainingDist = hypot(returnTargetCenter.x - cardCenter.x, returnTargetCenter.y - cardCenter.y)
            let speed = hypot(cardVelocity.x, cardVelocity.y)
            if remainingDist < 0.8 && speed < 14.0 && curveProgress < 0.008 && slideProgress < 0.008 {
                let finish = completionHandler
                stopImmediately()
                finish?()
            }
        }
    }
}

// MARK: - Zero-Copy Metal MTKView & CVMetalTextureCache Рендерер

struct MiniPlayerGenieCanvasView: UIViewRepresentable {
    @ObservedObject var director: MiniPlayerGenieDirector
    let containerSize: CGSize

    func makeCoordinator() -> MiniPlayerGenieRenderer {
        MiniPlayerGenieRenderer()
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: CGRect(origin: .zero, size: containerSize), device: context.coordinator.device)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.layer.isOpaque = false
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.isUserInteractionEnabled = false
        view.isHidden = true
        view.autoResizeDrawable = true
        view.delegate = context.coordinator

        context.coordinator.mtkView = view
        director.renderer = context.coordinator
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        director.renderer = context.coordinator
        if uiView.frame.size != containerSize {
            uiView.frame = CGRect(origin: .zero, size: containerSize)
        }
        let shouldShow = director.isMetalVisible && director.mode != .idle
        uiView.isHidden = !shouldShow
    }
}

final class MiniPlayerGenieRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipelineState: MTLRenderPipelineState?
    private let vertexBuffer: MTLBuffer?
    private let indexBuffer: MTLBuffer?
    private let indexCount: Int
    private var textureCache: CVMetalTextureCache?

    weak var mtkView: MTKView?

    // Кэш последнего валидного GPU-кадра, чтобы видео на паузе или 24fps рендерилось плавно на 120Hz
    private var cachedCVTexture: CVMetalTexture?
    private var cachedMetalTexture: MTLTexture?

    private static let cols = 32
    private static let rows = 44

    override init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()

        if let dev {
            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
            self.textureCache = cache

            let (vBuf, iBuf, iCount) = Self.buildMesh(device: dev, cols: Self.cols, rows: Self.rows)
            self.vertexBuffer = vBuf
            self.indexBuffer = iBuf
            self.indexCount = iCount
            self.pipelineState = Self.buildPipeline(device: dev)
        } else {
            self.vertexBuffer = nil
            self.indexBuffer = nil
            self.indexCount = 0
            self.pipelineState = nil
        }

        super.init()
    }

    private static func buildMesh(device: MTLDevice, cols: Int, rows: Int) -> (MTLBuffer?, MTLBuffer?, Int) {
        var vertices: [MiniPlayerMeshVertex] = []
        vertices.reserveCapacity((cols + 1) * (rows + 1))

        for r in 0...rows {
            let v = Float(r) / Float(rows)
            for c in 0...cols {
                let u = Float(c) / Float(cols)
                vertices.append(MiniPlayerMeshVertex(gridUV: SIMD2<Float>(u, v)))
            }
        }

        var indices: [UInt16] = []
        indices.reserveCapacity(cols * rows * 6)
        let strideCount = cols + 1
        for r in 0..<rows {
            for c in 0..<cols {
                let tl = UInt16(r * strideCount + c)
                let tr = tl + 1
                let bl = tl + UInt16(strideCount)
                let br = bl + 1
                indices.append(contentsOf: [tl, bl, tr, tr, bl, br])
            }
        }

        let vBuf = device.makeBuffer(bytes: vertices, length: vertices.count * MemoryLayout<MiniPlayerMeshVertex>.stride, options: .storageModeShared)
        let iBuf = device.makeBuffer(bytes: indices, length: indices.count * MemoryLayout<UInt16>.stride, options: .storageModeShared)
        return (vBuf, iBuf, indices.count)
    }

    private static func buildPipeline(device: MTLDevice) -> MTLRenderPipelineState? {
        guard let library = device.makeDefaultLibrary(),
              let vFunc = library.makeFunction(name: "miniPlayerGenieVertex"),
              let fFunc = library.makeFunction(name: "miniPlayerGenieFragment") else {
            return nil
        }

        let vertexDesc = MTLVertexDescriptor()
        vertexDesc.attributes[0].format = .float2
        vertexDesc.attributes[0].offset = 0
        vertexDesc.attributes[0].bufferIndex = 0
        vertexDesc.layouts[0].stride = MemoryLayout<MiniPlayerMeshVertex>.stride

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vFunc
        desc.fragmentFunction = fFunc
        desc.vertexDescriptor = vertexDesc
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        desc.colorAttachments[0].isBlendingEnabled = true
        desc.colorAttachments[0].rgbBlendOperation = .add
        desc.colorAttachments[0].alphaBlendOperation = .add
        // Предумноженная альфа для абсолютно чистых границ скругления
        desc.colorAttachments[0].sourceRGBBlendFactor = .one
        desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        desc.colorAttachments[0].sourceAlphaBlendFactor = .one
        desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        return try? device.makeRenderPipelineState(descriptor: desc)
    }

    func releaseCachedTexture() {
        cachedCVTexture = nil
        cachedMetalTexture = nil
    }

    @MainActor
    func renderFrame(director: MiniPlayerGenieDirector) {
        guard director.mode != .idle,
              let view = mtkView,
              let pipelineState,
              let commandQueue,
              let vertexBuffer,
              let indexBuffer,
              indexCount > 0 else {
            return
        }

        // Zero-copy захват свежего кадра из IOSurface прямо в GPU MTLTexture
        pullLatestVideoTexture(from: director.viewModel)
        if cachedMetalTexture == nil && director.shouldDeferUntexturedReveal() {
            return
        }

        guard let drawable = view.currentDrawable,
              let passDesc = view.currentRenderPassDescriptor else {
            return
        }

        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        passDesc.colorAttachments[0].storeAction = .store

        let texW = Float(cachedMetalTexture?.width ?? 16)
        let texH = Float(cachedMetalTexture?.height ?? 9)
        let uvRect = Self.aspectFillUVRect(texWidth: texW, texHeight: texH, targetSize: director.cardSize)

        var uniforms = MiniPlayerGenieUniforms(
            uvRect: uvRect,
            viewportSize: SIMD2<Float>(Float(max(1, director.viewportSize.width)), Float(max(1, director.viewportSize.height))),
            cardCenter: SIMD2<Float>(Float(director.cardCenter.x), Float(director.cardCenter.y)),
            cardSize: SIMD2<Float>(Float(director.cardSize.width), Float(director.cardSize.height)),
            sinkPos: SIMD2<Float>(Float(director.sinkPos.x), Float(director.sinkPos.y)),
            topInertiaOffset: SIMD2<Float>(Float(director.topInertiaOffset.x), Float(director.topInertiaOffset.y)),
            cornerRadius: Float(director.cornerRadius),
            curveProgress: Float(director.curveProgress),
            slideProgress: Float(director.slideProgress),
            globalScale: Float(director.globalScale),
            sinkWidth: 26.0,
            alpha: Float(director.alpha),
            hasTexture: cachedMetalTexture != nil ? 1.0 : 0.0,
            isTopSink: director.isTopSink ? 1.0 : 0.0
        )

        guard let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<MiniPlayerGenieUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<MiniPlayerGenieUniforms>.stride, index: 1)
        if let tex = cachedMetalTexture {
            encoder.setFragmentTexture(tex, index: 0)
        }
        encoder.drawIndexedPrimitives(
            type: .triangle,
            indexCount: indexCount,
            indexType: .uint16,
            indexBuffer: indexBuffer,
            indexBufferOffset: 0
        )
        encoder.endEncoding()

        // Удерживаем CVMetalTexture до завершения GPU-коммандбуфера (требование CoreVideo для стабильных 120fps)
        let frameRetain = cachedCVTexture
        cmdBuf.addCompletedHandler { _ in
            withExtendedLifetime(frameRetain) {}
        }

        cmdBuf.present(drawable)
        cmdBuf.commit()

        if view.isHidden {
            view.isHidden = false
        }
        director.notifyFirstFrameReady()
    }

    @MainActor
    private func pullLatestVideoTexture(from vm: PlayerViewModel?) {
        guard let vm,
              let cache = textureCache,
              let output = vm.ensureMetalVideoOutput(),
              let item = vm.player?.currentItem else {
            return
        }

        let hostTime = output.itemTime(forHostTime: CACurrentMediaTime())
        var pixelBuffer: CVPixelBuffer?

        if output.hasNewPixelBuffer(forItemTime: hostTime) {
            pixelBuffer = output.copyPixelBuffer(forItemTime: hostTime, itemTimeForDisplay: nil)
        } else if cachedMetalTexture == nil {
            // Первый захват даже если фильм сейчас на паузе
            pixelBuffer = output.copyPixelBuffer(forItemTime: item.currentTime(), itemTimeForDisplay: nil)
        }

        guard let pb = pixelBuffer else { return }

        let width = CVPixelBufferGetWidth(pb)
        let height = CVPixelBufferGetHeight(pb)
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pb,
            nil,
            .bgra8Unorm,
            width,
            height,
            0,
            &cvTex
        )
        if status == kCVReturnSuccess, let unwrapped = cvTex, let mtlTex = CVMetalTextureGetTexture(unwrapped) {
            self.cachedCVTexture = unwrapped
            self.cachedMetalTexture = mtlTex
        }
    }

    /// Точное соответствие `AVLayerVideoGravity.resizeAspectFill` для бесшовного стыка с `VideoLayerView`.
    private static func aspectFillUVRect(texWidth: Float, texHeight: Float, targetSize: CGSize) -> SIMD4<Float> {
        guard texWidth > 0, texHeight > 0, targetSize.width > 0, targetSize.height > 0 else {
            return SIMD4<Float>(0, 0, 1, 1)
        }
        let texAspect = texWidth / texHeight
        let targetAspect = Float(targetSize.width / targetSize.height)

        if texAspect > targetAspect {
            let scaleW = targetAspect / texAspect
            let offsetX = (1.0 - scaleW) * 0.5
            return SIMD4<Float>(offsetX, 0, scaleW, 1)
        } else {
            let scaleH = texAspect / targetAspect
            let offsetY = (1.0 - scaleH) * 0.5
            return SIMD4<Float>(0, offsetY, 1, scaleH)
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {}
}
