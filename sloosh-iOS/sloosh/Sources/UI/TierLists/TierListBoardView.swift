import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

// MARK: - Геометрия строк и сеток доски в глобальных координатах окна

struct BoardRowGeometry: Equatable {
    let rowId: String
    let frame: CGRect
}

struct BoardGridGeometry: Equatable {
    let rowId: String
    let frame: CGRect
}

struct BoardRowGeometryKey: PreferenceKey {
    static var defaultValue: [BoardRowGeometry] = []
    static func reduce(value: inout [BoardRowGeometry], nextValue: () -> [BoardRowGeometry]) {
        value.append(contentsOf: nextValue())
    }
}

struct BoardGridGeometryKey: PreferenceKey {
    static var defaultValue: [BoardGridGeometry] = []
    static func reduce(value: inout [BoardGridGeometry], nextValue: () -> [BoardGridGeometry]) {
        value.append(contentsOf: nextValue())
    }
}

private struct PoolHeaderHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 30
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 1 { value = next }
    }
}

// MARK: - 120Hz драйвер физики карточки (CADisplayLink с безопасным deinit)

private final class CardPhysicsLinkProxy: NSObject {
    var onTick: ((CADisplayLink) -> Void)?

    @objc func handleTick(_ link: CADisplayLink) {
        onTick?(link)
    }
}

private final class CardPhysicsLinkDriver {
    private var displayLink: CADisplayLink?
    private var proxy: CardPhysicsLinkProxy?

    var isRunning: Bool { displayLink != nil }

    func start(onTick: @escaping (CADisplayLink) -> Void) {
        guard displayLink == nil else { return }
        let proxy = CardPhysicsLinkProxy()
        proxy.onTick = onTick
        let link = CADisplayLink(target: proxy, selector: #selector(CardPhysicsLinkProxy.handleTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.proxy = proxy
        self.displayLink = link
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        proxy?.onTick = nil
        proxy = nil
    }

    deinit {
        displayLink?.invalidate()
    }
}

// MARK: - Изолированный 120fps физический движок карточки (1 публикация за кадр, без перерисовки доски)

private struct OverlayFrameState: Equatable {
    var position: CGPoint = .zero
    var liftYOffset: CGFloat = 0
    var scale: CGFloat = 1.0
    var altitude: Double = 0
    var grabAnchor: CGPoint = .zero
    var lagOffset: CGPoint = .zero
    var stretchVector: CGPoint = .zero
    var landingSquash: Double = 0
}

@MainActor
private final class TierBoardDragOverlayModel: ObservableObject {
    private enum PhysicsMode {
        case idle
        case dragging
        case landing(
            target: CGPoint,
            releaseSpeed: Double,
            flightDistance: Double,
            elapsed: Double,
            hasTouchedDown: Bool,
            onTouchdown: () -> Void,
            onComplete: () -> Void
        )
    }

    @Published var item: TierListItem?
    @Published var frame = OverlayFrameState()
    @Published var isVisible: Bool = false
    @Published var isLanding: Bool = false
    @Published var posterWidth: CGFloat = 68
    @Published var posterHeight: CGFloat = 100
    @Published private(set) var isReduceMotionEnabled: Bool = false

    var currentLiftYOffset: CGFloat { simLiftYOffset }

    private let linkDriver = CardPhysicsLinkDriver()
    private var mode: PhysicsMode = .idle

    // Неопубликованное состояние симуляции: все субшаги считаются локально без лишних Combine-уведомлений
    private var simPosition: CGPoint = .zero
    private var simLiftYOffset: CGFloat = 0
    private var simScale: CGFloat = 1.0
    private var simAltitude: Double = 0
    private var simGrabAnchor: CGPoint = .zero
    private var simLagOffset: CGPoint = .zero
    private var simStretchVector: CGPoint = .zero
    private var simLandingSquash: Double = 0

    private var targetPosition: CGPoint = .zero
    private var lastWindowPoint: CGPoint?
    private var lastWindowTimestamp: CFTimeInterval = 0
    private var screenVelocity: CGPoint = .zero
    private var prevStepVelocity: CGPoint = .zero
    private var filteredAccel: CGPoint = .zero

    private var posVel: CGPoint = .zero
    private var lagVel: CGPoint = .zero
    private var stretchVel: CGPoint = .zero
    private var scaleVel: Double = 0
    private var liftVel: Double = 0
    private var altitudeVel: Double = 0
    private var squashVel: Double = 0

    nonisolated init() {}

    func beginLift(
        item: TierListItem,
        at localCenter: CGPoint,
        grabOffset: CGPoint,
        windowPoint: CGPoint,
        width: CGFloat,
        height: CGFloat,
        reduceMotion: Bool
    ) {
        self.isReduceMotionEnabled = reduceMotion
        self.item = item
        self.posterWidth = width
        self.posterHeight = height
        self.simPosition = localCenter
        self.targetPosition = localCenter
        self.simGrabAnchor = CGPoint(
            x: clampCG(grabOffset.x / max(1, width * 0.5), min: -0.85, max: 0.85),
            y: clampCG(grabOffset.y / max(1, height * 0.5), min: -0.85, max: 0.85)
        )
        self.lastWindowPoint = windowPoint
        self.lastWindowTimestamp = CACurrentMediaTime()
        self.screenVelocity = .zero
        self.prevStepVelocity = .zero
        self.filteredAccel = .zero
        self.posVel = .zero
        self.simLagOffset = .zero
        self.lagVel = .zero
        self.simStretchVector = .zero
        self.stretchVel = .zero

        self.simLiftYOffset = 0
        self.simAltitude = 0
        self.isLanding = false
        self.isVisible = true

        // Тактильный упругий отрыв самой карточки от доски без 3D-наклонов
        if reduceMotion {
            self.simScale = 1.0
            self.simLandingSquash = 0
            self.scaleVel = 0
            self.liftVel = 0
            self.altitudeVel = 0
            self.squashVel = 0
        } else {
            self.simScale = 0.94
            self.simLandingSquash = -0.042
            self.scaleVel = 3.4
            self.liftVel = -140
            self.altitudeVel = 5.2
            self.squashVel = -0.45
        }

        publishFrameSnapshot()
        self.mode = .dragging
        ensureDisplayLinkRunning()
    }

    func updateFingerTarget(_ localCenter: CGPoint, windowPoint: CGPoint) {
        self.targetPosition = localCenter
        let now = CACurrentMediaTime()
        if let prev = lastWindowPoint {
            let dt = max(1.0 / 180.0, min(0.05, now - lastWindowTimestamp))
            let instVx = (windowPoint.x - prev.x) / CGFloat(dt)
            let instVy = (windowPoint.y - prev.y) / CGFloat(dt)
            let clampedVx = clampCG(instVx, min: -2000, max: 2000)
            let clampedVy = clampCG(instVy, min: -2000, max: 2000)
            screenVelocity.x = screenVelocity.x * 0.56 + clampedVx * 0.44
            screenVelocity.y = screenVelocity.y * 0.56 + clampedVy * 0.44
        }
        lastWindowPoint = windowPoint
        lastWindowTimestamp = now
    }

    /// Синхронизирует локальную позицию при автоскролле без ложной инерции.
    func syncAutoScrollPosition(_ localCenter: CGPoint) {
        let deltaX = localCenter.x - targetPosition.x
        let deltaY = localCenter.y - targetPosition.y
        targetPosition = localCenter
        simPosition.x += deltaX
        simPosition.y += deltaY
    }

    /// Мягкий кинетический микроимпульс самой карточки при проходе границы слота.
    func pulseSlotDetent(deltaX: Double, deltaY: Double) {
        guard !isReduceMotionEnabled, case .dragging = mode else { return }
        scaleVel += 0.52
        lagVel.x -= CGFloat(clampD(deltaX, min: -1, max: 1) * 26.0)
        lagVel.y -= CGFloat(clampD(deltaY, min: -1, max: 1) * 22.0)
    }

    func beginLanding(
        to target: CGPoint,
        reduceMotion: Bool,
        onTouchdown: @escaping () -> Void,
        onComplete: @escaping () -> Void
    ) {
        self.isReduceMotionEnabled = reduceMotion
        self.isLanding = true
        self.targetPosition = target

        if reduceMotion {
            self.simPosition = target
            self.simLiftYOffset = 0
            self.simScale = 1.0
            self.simAltitude = 0
            self.simLagOffset = .zero
            self.simStretchVector = .zero
            self.simLandingSquash = 0
            publishFrameSnapshot()
            self.mode = .idle
            self.isVisible = false
            self.isLanding = false
            self.item = nil
            stopDisplayLinkIfIdle()
            onTouchdown()
            onComplete()
            return
        }

        // Плавно сохраняем импульс броска карточки в траекторию посадки в слот
        self.posVel = CGPoint(
            x: clampCG(posVel.x * 0.55 + screenVelocity.x * 0.25, min: -920, max: 920),
            y: clampCG(posVel.y * 0.55 + screenVelocity.y * 0.25, min: -920, max: 920)
        )
        let releaseSpeed = hypot(Double(posVel.x), Double(posVel.y))
        let flightDistance = hypot(Double(target.x - simPosition.x), Double(target.y - simPosition.y))

        self.mode = .landing(
            target: target,
            releaseSpeed: releaseSpeed,
            flightDistance: flightDistance,
            elapsed: 0,
            hasTouchedDown: false,
            onTouchdown: onTouchdown,
            onComplete: onComplete
        )
        ensureDisplayLinkRunning()
    }

    func reset() {
        mode = .idle
        item = nil
        isVisible = false
        isLanding = false
        simPosition = .zero
        simLiftYOffset = 0
        simScale = 1.0
        simAltitude = 0
        simGrabAnchor = .zero
        simLagOffset = .zero
        simStretchVector = .zero
        simLandingSquash = 0
        frame = OverlayFrameState()
        lastWindowPoint = nil
        screenVelocity = .zero
        prevStepVelocity = .zero
        filteredAccel = .zero
        posVel = .zero
        lagVel = .zero
        stretchVel = .zero
        scaleVel = 0
        liftVel = 0
        altitudeVel = 0
        squashVel = 0
        stopDisplayLinkIfIdle()
    }

    private func publishFrameSnapshot() {
        frame = OverlayFrameState(
            position: simPosition,
            liftYOffset: simLiftYOffset,
            scale: simScale,
            altitude: simAltitude,
            grabAnchor: simGrabAnchor,
            lagOffset: simLagOffset,
            stretchVector: simStretchVector,
            landingSquash: simLandingSquash
        )
    }

    private func ensureDisplayLinkRunning() {
        guard !linkDriver.isRunning else { return }
        linkDriver.start { [weak self] link in
            MainActor.assumeIsolated {
                self?.stepPhysics(link)
            }
        }
    }

    private func stopDisplayLinkIfIdle() {
        if case .idle = mode {
            linkDriver.stop()
        }
    }

    private func stepPhysics(_ link: CADisplayLink) {
        let rawDt = link.targetTimestamp - link.timestamp
        let frameDt = min(max(rawDt, 1.0 / 120.0), 1.0 / 30.0)
        let subSteps = max(1, min(4, Int(ceil(frameDt / (1.0 / 120.0)))))
        let dt = frameDt / Double(subSteps)

        var stillActive = false
        for _ in 0..<subSteps {
            stillActive = stepSubframe(dt: dt)
            if !stillActive {
                break
            }
        }
        if stillActive {
            publishFrameSnapshot()
        }
    }

    private func stepSubframe(dt: Double) -> Bool {
        switch mode {
        case .idle:
            stopDisplayLinkIfIdle()
            return false

        case .dragging:
            // Затухание скорости пальца при паузе — карточка естественно выравнивается и доигрывает инерцию
            let idleAge = CACurrentMediaTime() - lastWindowTimestamp
            if idleAge > 0.022 {
                let decay = CGFloat(pow(0.004, dt))
                screenVelocity.x *= decay
                screenVelocity.y *= decay
                if abs(screenVelocity.x) < 1 { screenVelocity.x = 0 }
                if abs(screenVelocity.y) < 1 { screenVelocity.y = 0 }
            }

            // Плавная оценка ускорения для живого follow-through при рывках и остановке пальца
            let rawAx = clampD(Double(screenVelocity.x - prevStepVelocity.x) / dt, min: -5500, max: 5500)
            let rawAy = clampD(Double(screenVelocity.y - prevStepVelocity.y) / dt, min: -5500, max: 5500)
            let accAlpha = min(1.0, dt * 26.0)
            filteredAccel.x += CGFloat((rawAx - Double(filteredAccel.x)) * accAlpha)
            filteredAccel.y += CGFloat((rawAy - Double(filteredAccel.y)) * accAlpha)
            prevStepVelocity = screenVelocity

            if isReduceMotionEnabled {
                let followAlpha = min(1.0, CGFloat(dt) * 42.0)
                simPosition.x += (targetPosition.x - simPosition.x) * followAlpha
                simPosition.y += (targetPosition.y - simPosition.y) * followAlpha
                posVel = .zero
            } else {
                // Упругая пружина позиции с velocity-feedforward: держится близко к пальцу, но несёт живой вес и инерцию
                let ffVx = Double(screenVelocity.x) * 0.85
                let ffVy = Double(screenVelocity.y) * 0.85

                var px = Double(simPosition.x)
                var pvx = Double(posVel.x)
                let ax = 540.0 * (Double(targetPosition.x) - px) + 34.0 * (ffVx - pvx)
                pvx += ax * dt
                px += pvx * dt

                var py = Double(simPosition.y)
                var pvy = Double(posVel.y)
                let ay = 540.0 * (Double(targetPosition.y) - py) + 34.0 * (ffVy - pvy)
                pvy += ay * dt
                py += pvy * dt

                let dx = px - Double(targetPosition.x)
                let dy = py - Double(targetPosition.y)
                let dist = hypot(dx, dy)
                let maxTether = 22.0
                if dist > maxTether {
                    let ratio = maxTether / dist
                    px = Double(targetPosition.x) + dx * ratio
                    py = Double(targetPosition.y) + dy * ratio
                }

                simPosition = CGPoint(x: px, y: py)
                posVel = CGPoint(x: pvx, y: pvy)
            }

            let targetScale: Double = isReduceMotionEnabled ? 1.02 : 1.085
            let targetLift: Double = isReduceMotionEnabled ? -4.0 : -10.5
            let targetAlt: Double = 1.0

            var s = Double(simScale)
            stepSpring(&s, &scaleVel, target: targetScale, stiffness: 300, damping: 20, dt: dt)
            simScale = CGFloat(s)

            var lift = Double(simLiftYOffset)
            stepSpring(&lift, &liftVel, target: targetLift, stiffness: 270, damping: 19, dt: dt)
            simLiftYOffset = CGFloat(lift)

            stepSpring(&simAltitude, &altitudeVel, target: targetAlt, stiffness: 250, damping: 20, dt: dt)
            simAltitude = clampD(simAltitude, min: 0, max: 1.12)

            if isReduceMotionEnabled {
                simLagOffset = .zero
                simStretchVector = .zero
                simLandingSquash = 0
            } else {
                // Инерционный шлейф дальних частей карточки вокруг точки хвата
                let rawLagX = -Double(screenVelocity.x) * 0.0095 - Double(filteredAccel.x) * 0.0014
                let rawLagY = -Double(screenVelocity.y) * 0.0095 - Double(filteredAccel.y) * 0.0014
                let targetLag = softKnee(x: rawLagX, y: rawLagY, maxRadius: 9.5)

                var lx = Double(simLagOffset.x)
                var lvx = Double(lagVel.x)
                stepSpring(&lx, &lvx, target: targetLag.x, stiffness: 245, damping: 14.0, dt: dt)
                var ly = Double(simLagOffset.y)
                var lvy = Double(lagVel.y)
                stepSpring(&ly, &lvy, target: targetLag.y, stiffness: 245, damping: 14.0, dt: dt)
                simLagOffset = CGPoint(x: lx, y: ly)
                lagVel = CGPoint(x: lvx, y: lvy)

                // Направленное упругое растяжение вдоль вектора движения с сохранением площади
                let speed = hypot(Double(posVel.x), Double(posVel.y))
                let targetStretchX: Double
                let targetStretchY: Double
                if speed > 24.0 {
                    let mag = 0.062 * tanh(speed / 920.0)
                    targetStretchX = (Double(posVel.x) / speed) * mag
                    targetStretchY = (Double(posVel.y) / speed) * mag
                } else {
                    targetStretchX = 0
                    targetStretchY = 0
                }
                var sx = Double(simStretchVector.x)
                var svx = Double(stretchVel.x)
                stepSpring(&sx, &svx, target: targetStretchX, stiffness: 280, damping: 17.5, dt: dt)
                var sy = Double(simStretchVector.y)
                var svy = Double(stretchVel.y)
                stepSpring(&sy, &svy, target: targetStretchY, stiffness: 280, damping: 17.5, dt: dt)
                simStretchVector = CGPoint(x: sx, y: sy)
                stretchVel = CGPoint(x: svx, y: svy)

                stepSpring(&simLandingSquash, &squashVel, target: 0, stiffness: 300, damping: 16.5, dt: dt)
            }
            return true

        case .landing(let target, let releaseSpeed, let flightDistance, var elapsed, var hasTouchedDown, let onTouchdown, let onComplete):
            elapsed += dt

            let posK = hasTouchedDown ? 480.0 : 380.0
            let posC = hasTouchedDown ? 34.0 : 28.5

            var px = Double(simPosition.x)
            var pvx = Double(posVel.x)
            stepSpring(&px, &pvx, target: Double(target.x), stiffness: posK, damping: posC, dt: dt)
            simPosition.x = CGFloat(px)
            posVel.x = CGFloat(pvx)

            var py = Double(simPosition.y)
            var pvy = Double(posVel.y)
            stepSpring(&py, &pvy, target: Double(target.y), stiffness: posK, damping: posC, dt: dt)
            simPosition.y = CGFloat(py)
            posVel.y = CGFloat(pvy)

            let dist = hypot(Double(target.x - simPosition.x), Double(target.y - simPosition.y))

            // Момент посадки: живое физическое «припечатывание» и отскок САМОЙ карточки (без волн и миганий строки)
            if !hasTouchedDown && ((dist < 7.0 && simAltitude < 0.34) || elapsed > 0.32) {
                hasTouchedDown = true
                let impact = clampD(0.85 + releaseSpeed / 1500.0 + flightDistance / 650.0, min: 0.85, max: 1.35)
                scaleVel = -2.35 * impact
                squashVel = 1.85 * impact
                liftVel += 58.0 * impact
                lagVel.x += CGFloat(clampD(Double(posVel.x) * 0.055, min: -42, max: 42))
                lagVel.y += CGFloat(clampD(Double(posVel.y) * 0.055, min: -42, max: 42))
                onTouchdown()
            }

            var lift = Double(simLiftYOffset)
            stepSpring(&lift, &liftVel, target: 0, stiffness: hasTouchedDown ? 360 : 310, damping: hasTouchedDown ? 19.0 : 24.0, dt: dt)
            simLiftYOffset = CGFloat(lift)

            stepSpring(&simAltitude, &altitudeVel, target: 0, stiffness: hasTouchedDown ? 360 : 300, damping: hasTouchedDown ? 28 : 24, dt: dt)
            simAltitude = clampD(simAltitude, min: 0, max: 1.0)

            var s = Double(simScale)
            stepSpring(
                &s,
                &scaleVel,
                target: 1.0,
                stiffness: hasTouchedDown ? 390 : 280,
                damping: hasTouchedDown ? 16.5 : 22.0,
                dt: dt
            )
            simScale = CGFloat(s)

            stepSpring(&simLandingSquash, &squashVel, target: 0, stiffness: 340, damping: 15.0, dt: dt)

            let targetLag: (x: Double, y: Double)
            let targetStretchX: Double
            let targetStretchY: Double
            if hasTouchedDown {
                targetLag = (0, 0)
                targetStretchX = 0
                targetStretchY = 0
            } else {
                targetLag = softKnee(x: -Double(posVel.x) * 0.0055, y: -Double(posVel.y) * 0.0055, maxRadius: 6.5)
                let flightSpeed = hypot(Double(posVel.x), Double(posVel.y))
                if flightSpeed > 30.0 {
                    let mag = 0.045 * tanh(flightSpeed / 1000.0)
                    targetStretchX = (Double(posVel.x) / flightSpeed) * mag
                    targetStretchY = (Double(posVel.y) / flightSpeed) * mag
                } else {
                    targetStretchX = 0
                    targetStretchY = 0
                }
            }

            var lx = Double(simLagOffset.x)
            var lvx = Double(lagVel.x)
            stepSpring(&lx, &lvx, target: targetLag.x, stiffness: hasTouchedDown ? 280 : 260, damping: hasTouchedDown ? 15.5 : 16.0, dt: dt)
            var ly = Double(simLagOffset.y)
            var lvy = Double(lagVel.y)
            stepSpring(&ly, &lvy, target: targetLag.y, stiffness: hasTouchedDown ? 280 : 260, damping: hasTouchedDown ? 15.5 : 16.0, dt: dt)
            simLagOffset = CGPoint(x: lx, y: ly)
            lagVel = CGPoint(x: lvx, y: lvy)

            var sx = Double(simStretchVector.x)
            var svx = Double(stretchVel.x)
            stepSpring(&sx, &svx, target: targetStretchX, stiffness: hasTouchedDown ? 320 : 280, damping: hasTouchedDown ? 20 : 18, dt: dt)
            var sy = Double(simStretchVector.y)
            var svy = Double(stretchVel.y)
            stepSpring(&sy, &svy, target: targetStretchY, stiffness: hasTouchedDown ? 320 : 280, damping: hasTouchedDown ? 20 : 18, dt: dt)
            simStretchVector = CGPoint(x: sx, y: sy)
            stretchVel = CGPoint(x: svx, y: svy)

            let lagDist = hypot(lx, ly)
            let stretchDist = hypot(sx, sy)
            let isSettled = hasTouchedDown
                && dist < 0.45
                && abs(s - 1.0) < 0.003
                && abs(scaleVel) < 0.04
                && abs(simLandingSquash) < 0.003
                && abs(squashVel) < 0.04
                && lagDist < 0.15
                && stretchDist < 0.002
                && abs(lift) < 0.15
                && simAltitude < 0.015

            if isSettled || elapsed > 0.62 {
                if !hasTouchedDown {
                    onTouchdown()
                }
                simPosition = target
                simLiftYOffset = 0
                simScale = 1.0
                simAltitude = 0
                simLagOffset = .zero
                simStretchVector = .zero
                simLandingSquash = 0
                publishFrameSnapshot()
                mode = .idle
                isVisible = false
                isLanding = false
                item = nil
                stopDisplayLinkIfIdle()
                onComplete()
                return false
            } else {
                mode = .landing(
                    target: target,
                    releaseSpeed: releaseSpeed,
                    flightDistance: flightDistance,
                    elapsed: elapsed,
                    hasTouchedDown: hasTouchedDown,
                    onTouchdown: onTouchdown,
                    onComplete: onComplete
                )
                return true
            }
        }
    }

    private func stepSpring(
        _ value: inout Double,
        _ velocity: inout Double,
        target: Double,
        stiffness: Double,
        damping: Double,
        dt: Double
    ) {
        let acceleration = stiffness * (target - value) - damping * velocity
        velocity += acceleration * dt
        value += velocity * dt
    }

    private func softKnee(x: Double, y: Double, maxRadius: Double) -> (x: Double, y: Double) {
        let r = hypot(x, y)
        guard r > 0.0001 else { return (0, 0) }
        let compressed = maxRadius * tanh(r / maxRadius)
        let ratio = compressed / r
        return (x * ratio, y * ratio)
    }

    private func clampD(_ v: Double, min lo: Double, max hi: Double) -> Double {
        Swift.min(hi, Swift.max(lo, v))
    }

    private func clampCG(_ v: CGFloat, min lo: CGFloat, max hi: CGFloat) -> CGFloat {
        Swift.min(hi, Swift.max(lo, v))
    }
}

// MARK: - Точечная физика соседей (обновляет только 1–3 затронутые карточки на ≤35Hz с 120Hz CA-пружиной)

private struct TileMicroPose: Equatable {
    var offset: CGSize = .zero
    var scale: CGFloat = 1.0
    var isRecoiling: Bool = false
}

private struct PocketMagnetPose: Equatable {
    var pull: CGSize = .zero
    var proximity: CGFloat = 0
}

@MainActor
private final class TierTileFieldState: ObservableObject {
    @Published var pose = TileMicroPose()
    @Published var isPressed: Bool = false

    nonisolated init() {}

    func applyPose(_ next: TileMicroPose) {
        if pose != next {
            pose = next
        }
    }

    func reset() {
        if pose != TileMicroPose() {
            pose = TileMicroPose()
        }
        if isPressed {
            isPressed = false
        }
    }
}

@MainActor
private final class TierPocketFieldState: ObservableObject {
    @Published var magnet = PocketMagnetPose()

    nonisolated init() {}

    func apply(_ next: PocketMagnetPose) {
        if magnet != next {
            magnet = next
        }
    }

    func reset() {
        if magnet != PocketMagnetPose() {
            magnet = PocketMagnetPose()
        }
    }
}

@MainActor
private final class TierBoardFieldController {
    private var tileStates: [String: TierTileFieldState] = [:]
    let pocketState = TierPocketFieldState()

    private var activeRepelledIds: Set<String> = []
    private var activePressedId: String?
    private var activeRecoilIds: Set<String> = []
    private var recoilTask: Task<Void, Never>?

    private var lastAimRowId: String?
    private var lastAimPlaceholder: Int?
    private var lastAimPoint: CGPoint = .zero
    private var lastAimTimestamp: CFTimeInterval = 0

    nonisolated init() {}

    func tileState(for mediaId: String) -> TierTileFieldState {
        if let existing = tileStates[mediaId] {
            return existing
        }
        let created = TierTileFieldState()
        tileStates[mediaId] = created
        return created
    }

    func setPressed(mediaId: String) {
        if let prev = activePressedId, prev != mediaId {
            tileStates[prev]?.isPressed = false
        }
        activePressedId = mediaId
        let target = tileState(for: mediaId)
        if !target.isPressed {
            target.isPressed = true
        }
    }

    func clearPressed() {
        guard let prev = activePressedId else { return }
        activePressedId = nil
        if tileStates[prev]?.isPressed == true {
            tileStates[prev]?.isPressed = false
        }
    }

    func updateDragAim(
        rowId: String,
        otherMediaIds: [String],
        placeholderIndex: Int,
        aimLocal: CGPoint,
        posterWidth: CGFloat,
        posterHeight: CGFloat,
        itemSpacing: CGFloat,
        columnsCount: Int
    ) {
        let now = CACurrentMediaTime()
        let sameContext = (lastAimRowId == rowId && lastAimPlaceholder == placeholderIndex)
        if sameContext,
           (now - lastAimTimestamp) < 0.028,
           hypot(aimLocal.x - lastAimPoint.x, aimLocal.y - lastAimPoint.y) < 4.0 {
            return
        }
        lastAimRowId = rowId
        lastAimPlaceholder = placeholderIndex
        lastAimPoint = aimLocal
        lastAimTimestamp = now

        let stepX = posterWidth + itemSpacing
        let stepY = posterHeight + itemSpacing
        let radius = max(posterWidth, posterHeight) * 1.45

        var nextRepelled: Set<String> = []

        for (index, mediaId) in otherMediaIds.enumerated() {
            let visualIndex = index >= placeholderIndex ? index + 1 : index
            let cx = CGFloat(visualIndex % columnsCount) * stepX + posterWidth * 0.5
            let cy = CGFloat(visualIndex / columnsCount) * stepY + posterHeight * 0.5
            let dx = cx - aimLocal.x
            let dy = cy - aimLocal.y
            let dist = hypot(dx, dy)

            if dist > 1.0 && dist < radius {
                let linear = 1.0 - dist / radius
                let falloff = linear * linear
                let nextOffset = CGSize(
                    width: (dx / dist) * 5.0 * falloff,
                    height: (dy / dist) * 4.0 * falloff
                )
                let nextScale = 1.0 - 0.028 * falloff
                nextRepelled.insert(mediaId)

                let state = tileState(for: mediaId)
                let cur = state.pose
                if cur.isRecoiling
                    || abs(cur.offset.width - nextOffset.width) > 0.35
                    || abs(cur.offset.height - nextOffset.height) > 0.35
                    || abs(cur.scale - nextScale) > 0.004 {
                    state.applyPose(TileMicroPose(offset: nextOffset, scale: nextScale, isRecoiling: false))
                }
            }
        }

        // Сбрасываем только те карточки, которые вышли из радиуса влияния
        for staleId in activeRepelledIds where !nextRepelled.contains(staleId) {
            if !activeRecoilIds.contains(staleId) {
                tileStates[staleId]?.applyPose(TileMicroPose())
            }
        }
        activeRepelledIds = nextRepelled

        // Магнитный отклик единственного пустого слота-кармана
        let pocketCx = CGFloat(placeholderIndex % columnsCount) * stepX + posterWidth * 0.5
        let pocketCy = CGFloat(placeholderIndex / columnsCount) * stepY + posterHeight * 0.5
        let pdx = aimLocal.x - pocketCx
        let pdy = aimLocal.y - pocketCy
        let pDist = hypot(pdx, pdy)
        let pocketRadius = max(posterWidth, posterHeight) * 1.15
        let nextMagnet: PocketMagnetPose
        if pDist < pocketRadius {
            let prox = max(0, 1.0 - pDist / pocketRadius)
            if pDist > 0.5 {
                let pullWeight = min(1.0, pDist / 24.0) * prox
                nextMagnet = PocketMagnetPose(
                    pull: CGSize(
                        width: (pdx / pDist) * 2.5 * pullWeight,
                        height: (pdy / pDist) * 2.5 * pullWeight
                    ),
                    proximity: prox
                )
            } else {
                nextMagnet = PocketMagnetPose(pull: .zero, proximity: prox)
            }
        } else {
            nextMagnet = PocketMagnetPose()
        }

        let curM = pocketState.magnet
        if abs(curM.pull.width - nextMagnet.pull.width) > 0.3
            || abs(curM.pull.height - nextMagnet.pull.height) > 0.3
            || abs(curM.proximity - nextMagnet.proximity) > 0.03 {
            pocketState.apply(nextMagnet)
        }
    }

    func clearDragAim() {
        lastAimRowId = nil
        lastAimPlaceholder = nil
        lastAimTimestamp = 0
        for id in activeRepelledIds where !activeRecoilIds.contains(id) {
            tileStates[id]?.applyPose(TileMicroPose())
        }
        activeRepelledIds.removeAll()
        pocketState.reset()
    }

    func triggerLandingRecoil(otherMediaIds: [String], landedIndex: Int, columnsCount: Int) {
        recoilTask?.cancel()
        for prevId in activeRecoilIds {
            tileStates[prevId]?.applyPose(TileMicroPose())
        }
        activeRecoilIds.removeAll()

        let oCol = landedIndex % columnsCount
        let oLine = landedIndex / columnsCount
        var hitIds: Set<String> = []

        for (index, mediaId) in otherMediaIds.enumerated() {
            let visualIndex = index >= landedIndex ? index + 1 : index
            let dCol = (visualIndex % columnsCount) - oCol
            let dLine = (visualIndex / columnsCount) - oLine

            let pose: TileMicroPose?
            if dLine == 0 && abs(dCol) == 1 {
                pose = TileMicroPose(offset: CGSize(width: CGFloat(dCol) * 3.8, height: 0), scale: 0.976, isRecoiling: true)
            } else if dLine == 0 && abs(dCol) == 2 {
                pose = TileMicroPose(offset: CGSize(width: CGFloat(dCol > 0 ? 1 : -1) * 1.3, height: 0), scale: 0.992, isRecoiling: true)
            } else if dCol == 0 && abs(dLine) == 1 {
                pose = TileMicroPose(offset: CGSize(width: 0, height: CGFloat(dLine) * 2.8), scale: 0.984, isRecoiling: true)
            } else {
                pose = nil
            }

            if let pose {
                hitIds.insert(mediaId)
                tileState(for: mediaId).applyPose(pose)
            }
        }

        guard !hitIds.isEmpty else { return }
        activeRecoilIds = hitIds

        recoilTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 85_000_000)
            guard !Task.isCancelled, let self else { return }
            for id in hitIds {
                self.tileStates[id]?.applyPose(TileMicroPose())
            }
            self.activeRecoilIds.subtract(hitIds)
        }
    }

    func resetAll() {
        recoilTask?.cancel()
        recoilTask = nil
        clearPressed()
        clearDragAim()
        for id in activeRecoilIds {
            tileStates[id]?.applyPose(TileMicroPose())
        }
        activeRecoilIds.removeAll()
    }
}

private struct TierInteractiveTileView<Content: View>: View {
    @ObservedObject var tileState: TierTileFieldState
    let visualIndex: Int
    let placeholderIndex: Int?
    let baseX: CGFloat
    let baseY: CGFloat
    let reduceMotion: Bool
    let content: Content

    var body: some View {
        let isPressed = !reduceMotion && tileState.isPressed
        let pose = reduceMotion ? TileMicroPose() : tileState.pose
        let microAnimation: Animation? = reduceMotion
            ? nil
            : (pose.isRecoiling
                ? .spring(duration: 0.14, bounce: 0.12)
                : .spring(duration: 0.28, bounce: 0.20))

        // Лёгкая волновая задержка по дистанции от открытого слота (живая цепочка вместо монолита)
        let waveDelay: Double = {
            guard !reduceMotion, let pIdx = placeholderIndex else { return 0 }
            let slotDist = abs(visualIndex - pIdx)
            return min(Double(max(0, slotDist - 1)) * 0.018, 0.072)
        }()
        let slotAnimation: Animation? = reduceMotion
            ? nil
            : .spring(duration: 0.34, bounce: 0.18).delay(waveDelay)

        content
            .scaleEffect(isPressed ? 0.94 : 1.0)
            .animation(reduceMotion ? nil : .spring(duration: 0.18, bounce: 0.0), value: isPressed)
            .scaleEffect(pose.scale)
            .offset(pose.offset)
            .animation(microAnimation, value: pose)
            .offset(x: baseX, y: baseY)
            .animation(slotAnimation, value: visualIndex)
    }
}

private struct TierTargetPocketView: View {
    @ObservedObject var pocketState: TierPocketFieldState
    let slotIndex: Int
    let baseX: CGFloat
    let baseY: CGFloat
    let posterWidth: CGFloat
    let posterHeight: CGFloat
    let isDragging: Bool
    let reduceMotion: Bool

    var body: some View {
        let magnet = reduceMotion ? PocketMagnetPose() : pocketState.magnet
        let pocketScale: CGFloat = isDragging
            ? (reduceMotion ? 1.0 : (0.965 + 0.035 * magnet.proximity))
            : 0.94
        let fillOpacity = Double(0.065 + 0.035 * magnet.proximity)
        let slotSpring: Animation? = reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.16)
        let magnetSpring: Animation? = reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.14)

        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(Color.primary.opacity(fillOpacity))
            .frame(width: posterWidth, height: posterHeight)
            .scaleEffect(pocketScale)
            .opacity(isDragging ? 1.0 : 0.0)
            .offset(magnet.pull)
            .animation(magnetSpring, value: magnet)
            .offset(x: baseX, y: baseY)
            .animation(slotSpring, value: slotIndex)
            .animation(.easeOut(duration: 0.20), value: isDragging)
            .allowsHitTesting(false)
    }
}

// MARK: - Единая плитка постера (чистая, без обводок и лишних теней в сетке)

private struct TierPosterTileView: View, Equatable {
    let item: TierListItem
    let width: CGFloat
    let height: CGFloat

    static func == (lhs: TierPosterTileView, rhs: TierPosterTileView) -> Bool {
        lhs.item.mediaId == rhs.item.mediaId &&
        lhs.item.resolvedPosterURL == rhs.item.resolvedPosterURL &&
        lhs.item.title == rhs.item.title &&
        lhs.width == rhs.width &&
        lhs.height == rhs.height
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)

        Color(UIColor.tertiarySystemFill)
            .frame(width: width, height: height)
            .overlay {
                AsyncCachedImage(
                    url: item.resolvedPosterURL.flatMap { URL(string: $0) },
                    placeholder: { Color.clear },
                    content: { image in
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    },
                    fallback: {
                        ZStack {
                            Color(UIColor.tertiarySystemFill)
                            Text(item.title)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .lineLimit(3)
                                .padding(4)
                        }
                    }
                )
            }
            .clipShape(shape)
    }
}

private struct DraggedCardOverlayView: View {
    @ObservedObject var model: TierBoardDragOverlayModel

    private let shaderPad: CGFloat = 18

    var body: some View {
        if model.isVisible, let item = model.item {
            let f = model.frame
            let alt = max(0, min(1.0, f.altitude))
            let shadowX = -f.lagOffset.x * 0.42 * CGFloat(alt)
            let shadowY = CGFloat(alt * 14) - f.lagOffset.y * 0.32 * CGFloat(alt)
            let shadowRadius = 4 + CGFloat(alt * 16)

            ZStack {
                // Аналитическая тень от простого скруглённого прямоугольника (быстрый путь GPU без блюра Metal-текстуры)
                if alt > 0.01 {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(UIColor.tertiarySystemFill))
                        .frame(
                            width: max(8, model.posterWidth - 14),
                            height: max(8, model.posterHeight - 14)
                        )
                        .shadow(
                            color: Color.black.opacity(0.32 * alt),
                            radius: shadowRadius,
                            x: shadowX,
                            y: shadowY
                        )
                }

                TierPosterTileView(
                    item: item,
                    width: model.posterWidth,
                    height: model.posterHeight
                )
                .equatable()
                .padding(shaderPad)
                .distortionEffect(
                    ShaderLibrary.tierCardFluidPhysics(
                        .float2(CGSize(width: model.posterWidth, height: model.posterHeight)),
                        .float(Float(shaderPad)),
                        .float2(f.grabAnchor),
                        .float2(f.lagOffset),
                        .float2(f.stretchVector),
                        .float(Float(f.landingSquash))
                    ),
                    maxSampleOffset: CGSize(width: shaderPad, height: shaderPad),
                    isEnabled: !model.isReduceMotionEnabled
                )
                .padding(-shaderPad)
            }
            .scaleEffect(f.scale)
            .offset(
                x: f.position.x - model.posterWidth * 0.5,
                y: f.position.y - model.posterHeight * 0.5 + f.liftYOffset
            )
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Единый чип уровня в стиле Apple Tinted Liquid Glass

/// Минималистичная стеклянная плитка уровня с деликатным цветным тинтом и контрастной буквой цвета уровня.
/// Выглядит одинаково ярко и контрастно как в редакторе, так и при просмотре опубликованного тир-листа.
struct TierChipBadge: View {
    let label: String
    let colorHex: String
    var fontSize: CGFloat = 19
    var cornerRadius: CGFloat = 11
    var horizontalPadding: CGFloat = 4
    var isEmphasized: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    static func accentColor(hex: String, scheme: ColorScheme) -> Color {
        let resolvedHex = TierRowPalette.displayHex(for: hex)
        guard let base = UIColor(hex: resolvedHex) else { return .secondary }
        if scheme == .dark {
            return Color(base)
        }
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if base.getHue(&h, saturation: &s, brightness: &b, alpha: &a) {
            let adjustedBrightness = min(b, 0.62)
            let adjustedSaturation = min(1.0, s * 1.15)
            return Color(UIColor(hue: h, saturation: adjustedSaturation, brightness: adjustedBrightness, alpha: a))
        }
        return Color(base)
    }

    var body: some View {
        let accent = Self.accentColor(hex: colorHex, scheme: colorScheme)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let tintOpacity: Double = colorScheme == .dark
            ? (isEmphasized ? 0.30 : 0.22)
            : (isEmphasized ? 0.22 : 0.15)
        let borderOpacity: Double = colorScheme == .dark
            ? (isEmphasized ? 0.56 : 0.38)
            : (isEmphasized ? 0.44 : 0.30)

        ZStack {
            shape
                .fill(accent.opacity(tintOpacity))
                .glassEffect(.regular, in: shape)

            shape
                .strokeBorder(accent.opacity(borderOpacity), lineWidth: 0.75)

            Text(label)
                .font(.system(size: fontSize, weight: .bold))
                .foregroundStyle(accent)
                .minimumScaleFactor(0.38)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, horizontalPadding)
        }
    }
}

/// Минималистичная доска тир-листа в стиле Apple:
/// - Детерминированная 4-колоночная сетка на явных координатах (.offset): все соседние карточки
///   плавно расступаются по X и Y (включая переносы строк) на аппаратных 120fps пружинах.
/// - Изолированный 120Hz GPU-движок упругой физики карточки: пружинная инерция за пальцем,
///   мягкий шлейф относительно точки хвата, направленное растяжение с сохранением площади
///   и упругая посадка самой карточки в слот без 3D-наклонов и посторонних волн.
/// - Точная симметричная математика границ влево/вправо/вверх/вниз и аналитическая точка приземления.
/// - Деликатная глубина резкости (optical rack focus): неактивные уровни мягко размываются,
///   выделяя целевой уровень в кристальном фокусе.
struct TierListBoardView: View {
    enum Mode { case edit, view }
    @ObservedObject private var artwork = MediaOverridesRepository.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let mode: Mode
    @Binding var rows: [TierRow]
    @Binding var unranked: [TierListItem]
    @Binding var isDraggingActive: Bool
    var onTapItem: ((TierListItem) -> Void)?
    var onTapRow: ((TierRow) -> Void)?
    var onAddMovies: (() -> Void)?
    var onOpenDetails: ((TierListItem) -> Void)?
    var onScrollRequest: ((String) -> Void)?

    init(
        mode: Mode,
        rows: Binding<[TierRow]>,
        unranked: Binding<[TierListItem]>,
        isDraggingActive: Binding<Bool> = .constant(false),
        onTapItem: ((TierListItem) -> Void)? = nil,
        onTapRow: ((TierRow) -> Void)? = nil,
        onAddMovies: (() -> Void)? = nil,
        onOpenDetails: ((TierListItem) -> Void)? = nil,
        onScrollRequest: ((String) -> Void)? = nil
    ) {
        self.mode = mode
        self._rows = rows
        self._unranked = unranked
        self._isDraggingActive = isDraggingActive
        self.onTapItem = onTapItem
        self.onTapRow = onTapRow
        self.onAddMovies = onAddMovies
        self.onOpenDetails = onOpenDetails
        self.onScrollRequest = onScrollRequest
    }

    // MARK: - Состояние геометрии и взаимодействия

    @State private var overlayModel = TierBoardDragOverlayModel()
    @State private var fieldController = TierBoardFieldController()
    @State private var rowGeometries: [BoardRowGeometry] = []
    @State private var gridGeometries: [BoardGridGeometry] = []
    @State private var boardGlobalFrame: CGRect = .zero
    @State private var boardWidth: CGFloat = UIScreen.main.bounds.width
    @State private var poolHeaderHeight: CGFloat = 30

    @State private var activeDraggedItem: TierListItem?
    @State private var draggedFromRowId: String?
    @State private var draggedFromIndex: Int = 0
    @State private var targetRowId: String?
    @State private var targetIndex: Int = 0
    @State private var lastDragWindowPoint: CGPoint = .zero
    @State private var grabOffset: CGPoint = .zero
    @State private var isDragging = false
    @State private var isLanding = false
    @State private var dragSessionId: Int = 0
    @State private var landingGeneration: Int = 0
    @State private var landingWatchdogTask: Task<Void, Never>?
    @State private var pendingLanding: (mediaId: String, destinationRow: String, index: Int)?

    // MARK: - Адаптивные пропорции доски (единые 16pt поля и ровные 4 колонки)

    private let outerHorizontalPadding: CGFloat = 16
    private let rowInnerPadding: CGFloat = 8
    private let rowSpacing: CGFloat = 10
    private let poolTopPadding: CGFloat = 6
    private let poolHeaderSpacing: CGFloat = 10
    private let chipWidth: CGFloat = 48
    private let chipToGridSpacing: CGFloat = 10
    private let itemSpacing: CGFloat = 6
    private let columnsCount: Int = 4

    private var gridLeadingX: CGFloat {
        outerHorizontalPadding + rowInnerPadding + chipWidth + chipToGridSpacing
    }

    private var posterWidth: CGFloat {
        let rowContentWidth = max(240, boardWidth - outerHorizontalPadding * 2 - rowInnerPadding * 2)
        let gridWidth = max(180, rowContentWidth - chipWidth - chipToGridSpacing)
        let raw = (gridWidth - itemSpacing * CGFloat(columnsCount - 1)) / CGFloat(columnsCount)
        let halfPointFloored = floor(raw * 2) / 2
        return min(84, max(54, halfPointFloored))
    }

    private var posterHeight: CGFloat {
        round(posterWidth * 1.48)
    }

    private var isInteracting: Bool {
        activeDraggedItem != nil || isDragging || isLanding
    }

    var body: some View {
        boardStack
            .onPreferenceChange(BoardRowGeometryKey.self) { rowGeometries = $0 }
            .onPreferenceChange(BoardGridGeometryKey.self) { gridGeometries = $0 }
            .onPreferenceChange(PoolHeaderHeightKey.self) { poolHeaderHeight = $0 }
            .overlay(alignment: .topLeading) {
                DraggedCardOverlayView(model: overlayModel)
                    .zIndex(999)
            }
            .background(
                GeometryReader { geo in
                    let frame = geo.frame(in: .global)
                    Color.clear
                        .onAppear {
                            boardGlobalFrame = frame
                            if frame.width > 100 { boardWidth = frame.width }
                        }
                        .onChange(of: frame) { _, newFrame in
                            boardGlobalFrame = newFrame
                            if newFrame.width > 100 { boardWidth = newFrame.width }
                            if activeDraggedItem != nil && !isLanding && lastDragWindowPoint != .zero {
                                let localPoint = CGPoint(
                                    x: lastDragWindowPoint.x - newFrame.minX - grabOffset.x,
                                    y: lastDragWindowPoint.y - newFrame.minY - grabOffset.y
                                )
                                overlayModel.syncAutoScrollPosition(localPoint)
                            }
                        }
                }
            )
            .background {
                if mode == .edit {
                    BoardDragGestureHost(
                        onHitTestItem: { windowPoint in
                            hitTestItem(at: windowPoint)
                        },
                        onTouchDown: { windowPoint in
                            handleTouchDown(at: windowPoint)
                        },
                        onTouchUp: {
                            handleTouchUp()
                        },
                        onLift: { item, sourceRowId, cardFrame, windowPoint, liveBoardOrigin in
                            startDragging(
                                item: item,
                                sourceRowId: sourceRowId,
                                cardFrame: cardFrame,
                                windowPoint: windowPoint,
                                liveBoardOrigin: liveBoardOrigin
                            )
                        },
                        onMove: { windowPoint, liveBoardOrigin in
                            handleDragMoved(windowPoint: windowPoint, liveBoardOrigin: liveBoardOrigin)
                        },
                        onDrop: {
                            commitMove()
                        },
                        onCancel: {
                            cancelDrag()
                        }
                    )
                    .allowsHitTesting(false)
                }
            }
            .tint(.primary)
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { cancelDragImmediately() }
            }
            .onDisappear { cancelDragImmediately() }
    }

    // MARK: - Структура доски

    @ViewBuilder
    private var boardStack: some View {
        VStack(alignment: .leading, spacing: rowSpacing) {
            ForEach(rows) { row in
                tierRow(row)
            }
            if mode == .edit || !unranked.isEmpty {
                poolRow
                    .padding(.top, poolTopPadding)
            }
        }
        .padding(.horizontal, outerHorizontalPadding)
    }

    // MARK: - Строка уровня с деликатным фокусом глубины резкости

    @ViewBuilder
    private func tierRow(_ row: TierRow) -> some View {
        let isTargeted = isDragging && targetRowId == row.id
        let isReceded = isDragging && targetRowId != nil && targetRowId != row.id
        let otherItems = displayedOtherItems(for: row.id, sourceItems: row.items)
        let placeholderIdx = placeholderIndex(for: row.id, otherCount: otherItems.count)
        let totalSlots = otherItems.count + (placeholderIdx != nil ? 1 : 0)
        let rowGridHeight = gridHeight(forSlotCount: totalSlots)

        HStack(alignment: .top, spacing: chipToGridSpacing) {
            chip(row: row, isTargeted: isTargeted, height: rowGridHeight)
            itemsGrid(
                rowId: row.id,
                otherItems: otherItems,
                placeholderIndex: placeholderIdx,
                gridHeight: rowGridHeight
            )
        }
        .padding(rowInnerPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(isTargeted ? Color.primary.opacity(0.035) : .clear)
                )
        )
        .opacity(isReceded ? 0.56 : 1.0)
        .scaleEffect(isReceded && !reduceMotion ? 0.988 : 1.0)
        .animation(
            reduceMotion ? .easeOut(duration: 0.16) : .spring(duration: 0.30, bounce: 0.08),
            value: isReceded
        )
        .animation(.easeOut(duration: 0.18), value: isTargeted)
        .id(row.id)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: BoardRowGeometryKey.self,
                    value: [BoardRowGeometry(rowId: row.id, frame: geo.frame(in: .global))]
                )
            }
        )
    }

    // MARK: - Чип уровня (без .disabled в режиме просмотра — одинаковая яркость и контраст)

    @ViewBuilder
    private func chip(row: TierRow, isTargeted: Bool, height: CGFloat) -> some View {
        let badge = TierChipBadge(
            label: row.label,
            colorHex: row.colorHex,
            fontSize: 19,
            cornerRadius: 11,
            isEmphasized: isTargeted
        )
        .frame(width: chipWidth, height: height)
        .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.14), value: height)

        if mode == .edit {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onTapRow?(row)
            } label: {
                badge
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Уровень \(row.label)")
            .accessibilityHint("Настроить название, цвет и порядок")
        } else {
            badge
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Уровень \(row.label)")
        }
    }

    // MARK: - Детерминированная 4-колоночная сетка с аппаратной 120fps анимацией сдвига карточек

    private func displayedOtherItems(for rowId: String, sourceItems: [TierListItem]) -> [TierListItem] {
        guard isInteracting, let dragged = activeDraggedItem else {
            return sourceItems
        }
        return sourceItems.filter { $0.mediaId != dragged.mediaId }
    }

    private func placeholderIndex(for rowId: String, otherCount: Int) -> Int? {
        guard isInteracting, activeDraggedItem != nil, targetRowId == rowId else {
            return nil
        }
        return min(max(0, targetIndex), otherCount)
    }

    private func gridHeight(forSlotCount slotCount: Int) -> CGFloat {
        let lines = max(1, (slotCount + columnsCount - 1) / columnsCount)
        return CGFloat(lines) * posterHeight + CGFloat(lines - 1) * itemSpacing
    }

    @ViewBuilder
    private func itemsGrid(
        rowId: String,
        otherItems: [TierListItem],
        placeholderIndex: Int?,
        gridHeight: CGFloat
    ) -> some View {
        let stepX = posterWidth + itemSpacing
        let stepY = posterHeight + itemSpacing
        let slotSpring: Animation? = reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.16)

        ZStack(alignment: .topLeading) {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: gridHeight)
                .contentShape(Rectangle())

            if let pIdx = placeholderIndex {
                let px = CGFloat(pIdx % columnsCount) * stepX
                let py = CGFloat(pIdx / columnsCount) * stepY
                TierTargetPocketView(
                    pocketState: fieldController.pocketState,
                    slotIndex: pIdx,
                    baseX: px,
                    baseY: py,
                    posterWidth: posterWidth,
                    posterHeight: posterHeight,
                    isDragging: isDragging,
                    reduceMotion: reduceMotion
                )
            }

            ForEach(Array(otherItems.enumerated()), id: \.element.mediaId) { index, item in
                let visualIndex = (placeholderIndex != nil && index >= placeholderIndex!) ? index + 1 : index
                let x = CGFloat(visualIndex % columnsCount) * stepX
                let y = CGFloat(visualIndex / columnsCount) * stepY

                TierInteractiveTileView(
                    tileState: fieldController.tileState(for: item.mediaId),
                    visualIndex: visualIndex,
                    placeholderIndex: placeholderIndex,
                    baseX: x,
                    baseY: y,
                    reduceMotion: reduceMotion,
                    content: itemCell(item: item)
                )
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .frame(maxWidth: .infinity, minHeight: gridHeight, maxHeight: gridHeight, alignment: .topLeading)
        .animation(slotSpring, value: gridHeight)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: BoardGridGeometryKey.self,
                    value: [BoardGridGeometry(rowId: rowId, frame: geo.frame(in: .global))]
                )
            }
        )
    }

    // MARK: - Ячейка постера

    @ViewBuilder
    private func itemCell(item: TierListItem) -> some View {
        TierPosterTileView(
            item: item,
            width: posterWidth,
            height: posterHeight
        )
        .equatable()
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isInteracting else { return }
            if mode == .edit {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onTapItem?(item)
            } else {
                onOpenDetails?(item)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title)
        .accessibilityHint(mode == .edit ? "Выбрать уровень или удержать для переноса" : "Открыть фильм")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            if mode == .edit { onTapItem?(item) } else { onOpenDetails?(item) }
        }
    }

    // MARK: - Пул «Не распределено»

    private var poolRow: some View {
        let isTargeted = isDragging && targetRowId == TierBoardPolicy.pool
        let isReceded = isDragging && targetRowId != nil && targetRowId != TierBoardPolicy.pool
        let otherItems = displayedOtherItems(for: TierBoardPolicy.pool, sourceItems: unranked)
        let placeholderIdx = placeholderIndex(for: TierBoardPolicy.pool, otherCount: otherItems.count)
        let totalSlots = otherItems.count + (placeholderIdx != nil ? 1 : 0)
        let poolGridHeight = gridHeight(forSlotCount: totalSlots)

        return VStack(alignment: .leading, spacing: poolHeaderSpacing) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("Не распределено")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    if !unranked.isEmpty {
                        Text("\(unranked.count)")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color(UIColor.tertiarySystemFill), in: Capsule())
                    }
                }

                Spacer()

                if mode == .edit && !unranked.isEmpty {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onAddMovies?()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 12, weight: .bold))
                            Text("Добавить")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.primary)
                        .glassForeground()
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .contentShape(.capsule)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.glassPress)
                }
            }
            .frame(minHeight: 30)
            .padding(.horizontal, 2)
            .background(
                GeometryReader { geo in
                    Color.clear.preference(key: PoolHeaderHeightKey.self, value: geo.size.height)
                }
            )

            if totalSlots == 0 && mode == .edit {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onAddMovies?()
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(Color(UIColor.tertiarySystemFill))
                                .frame(width: 40, height: 40)
                            Image(systemName: "plus")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.primary)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Добавить фильмы")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("Поиск, избранное и подборки")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 74)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color(UIColor.secondarySystemGroupedBackground))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(isTargeted ? Color.primary.opacity(0.035) : .clear)
                            )
                    )
                }
                .buttonStyle(.plain)
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: BoardGridGeometryKey.self,
                            value: [BoardGridGeometry(rowId: TierBoardPolicy.pool, frame: geo.frame(in: .global))]
                        )
                    }
                )
            } else {
                HStack(alignment: .top, spacing: chipToGridSpacing) {
                    TierChipBadge(
                        label: "?",
                        colorHex: "8E8E93",
                        fontSize: 19,
                        cornerRadius: 11,
                        isEmphasized: isTargeted
                    )
                    .frame(width: chipWidth, height: poolGridHeight)
                    .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.14), value: poolGridHeight)

                    itemsGrid(
                        rowId: TierBoardPolicy.pool,
                        otherItems: otherItems,
                        placeholderIndex: placeholderIdx,
                        gridHeight: poolGridHeight
                    )
                }
                .padding(rowInnerPadding)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(UIColor.secondarySystemGroupedBackground).opacity(0.75))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(isTargeted ? Color.primary.opacity(0.035) : .clear)
                        )
                )
                .id(TierBoardPolicy.pool)
            }
        }
        .opacity(isReceded ? 0.56 : 1.0)
        .scaleEffect(isReceded && !reduceMotion ? 0.988 : 1.0)
        .animation(
            reduceMotion ? .easeOut(duration: 0.16) : .spring(duration: 0.30, bounce: 0.08),
            value: isReceded
        )
        .animation(.easeOut(duration: 0.18), value: isTargeted)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: BoardRowGeometryKey.self,
                    value: [BoardRowGeometry(rowId: TierBoardPolicy.pool, frame: geo.frame(in: .global))]
                )
            }
        )
    }

    // MARK: - Математический hit-test по сетке (без 60 PreferenceKey на карточках)

    private func hitTestItem(at windowPoint: CGPoint, flushLanding: Bool = true) -> (TierListItem, String, CGRect)? {
        if flushLanding && isLanding {
            flushPendingLandingIfNeeded()
        }
        guard activeDraggedItem == nil else { return nil }

        let stepX = posterWidth + itemSpacing
        let stepY = posterHeight + itemSpacing

        for grid in gridGeometries {
            guard grid.frame.insetBy(dx: -4, dy: -4).contains(windowPoint) else { continue }
            let items: [TierListItem] = {
                if grid.rowId == TierBoardPolicy.pool { return unranked }
                return rows.first(where: { $0.id == grid.rowId })?.items ?? []
            }()
            guard !items.isEmpty else { continue }

            let localX = windowPoint.x - grid.frame.minX
            let localY = windowPoint.y - grid.frame.minY
            let col = Int(floor((localX + itemSpacing * 0.5) / stepX))
            let line = Int(floor((localY + itemSpacing * 0.5) / stepY))
            guard col >= 0, col < columnsCount, line >= 0 else { continue }
            let index = line * columnsCount + col
            guard items.indices.contains(index) else { continue }

            let cardFrame = CGRect(
                x: grid.frame.minX + CGFloat(col) * stepX,
                y: grid.frame.minY + CGFloat(line) * stepY,
                width: posterWidth,
                height: posterHeight
            )
            if cardFrame.insetBy(dx: -4, dy: -4).contains(windowPoint) {
                return (items[index], grid.rowId, cardFrame)
            }
        }
        return nil
    }

    // MARK: - Подъём, ведение и живое физическое приземление карточки

    private func handleTouchDown(at windowPoint: CGPoint) {
        guard !reduceMotion, !isInteracting else { return }
        if let (item, _, _) = hitTestItem(at: windowPoint, flushLanding: false) {
            fieldController.setPressed(mediaId: item.mediaId)
        }
    }

    private func handleTouchUp() {
        fieldController.clearPressed()
    }

    private func startDragging(
        item: TierListItem,
        sourceRowId: String,
        cardFrame: CGRect,
        windowPoint: CGPoint,
        liveBoardOrigin: CGPoint?
    ) {
        fieldController.clearPressed()
        flushPendingLandingIfNeeded()

        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        let boardOrigin = liveBoardOrigin ?? boardGlobalFrame.origin
        let computedGrabOffset = CGPoint(x: windowPoint.x - cardFrame.midX, y: windowPoint.y - cardFrame.midY)
        grabOffset = computedGrabOffset

        let startIndex = currentIndex(for: item.mediaId, in: sourceRowId) ?? 0
        let cardLocalCenter = CGPoint(
            x: cardFrame.midX - boardOrigin.x,
            y: cardFrame.midY - boardOrigin.y
        )

        lastDragWindowPoint = windowPoint
        dragSessionId += 1
        let session = dragSessionId

        // Атомарная подмена в пиксель + запуск 120Hz упругой физики отрыва карточки
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            activeDraggedItem = item
            draggedFromRowId = sourceRowId
            draggedFromIndex = startIndex
            targetRowId = sourceRowId
            targetIndex = startIndex
            isDragging = false
            isLanding = false
            isDraggingActive = true
            overlayModel.beginLift(
                item: item,
                at: cardLocalCenter,
                grabOffset: computedGrabOffset,
                windowPoint: windowPoint,
                width: posterWidth,
                height: posterHeight,
                reduceMotion: reduceMotion
            )
        }

        // Следующий тик: плавное появление кармана и мягкое размытие неактивных уровней
        DispatchQueue.main.async {
            guard dragSessionId == session, activeDraggedItem?.mediaId == item.mediaId, !isLanding else { return }
            withAnimation(reduceMotion ? .easeOut(duration: 0.16) : .spring(duration: 0.28, bounce: 0.16)) {
                isDragging = true
            }
        }
    }

    private func handleDragMoved(windowPoint: CGPoint, liveBoardOrigin: CGPoint?) {
        guard activeDraggedItem != nil, !isLanding else { return }

        lastDragWindowPoint = windowPoint
        let boardOrigin = liveBoardOrigin ?? boardGlobalFrame.origin
        let localPoint = CGPoint(
            x: windowPoint.x - boardOrigin.x - grabOffset.x,
            y: windowPoint.y - boardOrigin.y - grabOffset.y
        )
        overlayModel.updateFingerTarget(localPoint, windowPoint: windowPoint)

        // Точный визуальный центр поднятой карточки в координатах окна
        let aimPoint = CGPoint(
            x: windowPoint.x - grabOffset.x,
            y: windowPoint.y - grabOffset.y + overlayModel.currentLiftYOffset
        )

        guard let newTargetRowId = findTargetRow(at: aimPoint) else { return }
        let newTargetIndex = findTargetIndex(in: newTargetRowId, at: aimPoint)

        if !reduceMotion,
           let gridFrame = gridGeometries.first(where: { $0.rowId == newTargetRowId })?.frame,
           gridFrame.width > 1 {
            let aimLocal = CGPoint(
                x: aimPoint.x - gridFrame.minX,
                y: aimPoint.y - gridFrame.minY
            )
            fieldController.updateDragAim(
                rowId: newTargetRowId,
                otherMediaIds: otherMediaIds(in: newTargetRowId),
                placeholderIndex: newTargetIndex,
                aimLocal: aimLocal,
                posterWidth: posterWidth,
                posterHeight: posterHeight,
                itemSpacing: itemSpacing,
                columnsCount: columnsCount
            )
        }

        if newTargetRowId != targetRowId || newTargetIndex != targetIndex {
            let deltaCol: Double = (newTargetRowId == targetRowId)
                ? Double((newTargetIndex % columnsCount) - (targetIndex % columnsCount))
                : 0
            let deltaRow: Double = {
                if newTargetRowId != targetRowId {
                    let oldOrder = rowOrderIndex(for: targetRowId)
                    let newOrder = rowOrderIndex(for: newTargetRowId)
                    return Double(newOrder - oldOrder)
                }
                return Double((newTargetIndex / columnsCount) - (targetIndex / columnsCount))
            }()

            withAnimation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.16)) {
                targetRowId = newTargetRowId
                targetIndex = newTargetIndex
            }
            overlayModel.pulseSlotDetent(deltaX: deltaCol, deltaY: deltaRow)
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    private func commitMove() {
        guard !isLanding, let dragged = activeDraggedItem else {
            cancelDragImmediately()
            return
        }

        dragSessionId += 1
        let destinationRow = targetRowId ?? draggedFromRowId ?? TierBoardPolicy.pool
        let finalIndex = targetRowId != nil ? targetIndex : draggedFromIndex

        let targetLocalCenter = slotLocalCenter(rowId: destinationRow, index: finalIndex)
        startPhysicalLanding(
            mediaId: dragged.mediaId,
            destinationRow: destinationRow,
            index: finalIndex,
            targetCenter: targetLocalCenter,
            triggerTouchdownHaptic: true
        )
    }

    private func cancelDrag() {
        guard !isLanding, let dragged = activeDraggedItem else {
            cancelDragImmediately()
            return
        }

        dragSessionId += 1
        let originRow = draggedFromRowId ?? targetRowId ?? TierBoardPolicy.pool
        let originIndex = draggedFromIndex

        let originCenter = slotLocalCenter(rowId: originRow, index: originIndex)
        startPhysicalLanding(
            mediaId: dragged.mediaId,
            destinationRow: originRow,
            index: originIndex,
            targetCenter: originCenter,
            triggerTouchdownHaptic: false
        )
    }

    private func startPhysicalLanding(
        mediaId: String,
        destinationRow: String,
        index: Int,
        targetCenter: CGPoint,
        triggerTouchdownHaptic: Bool
    ) {
        landingGeneration += 1
        let generation = landingGeneration
        pendingLanding = (mediaId: mediaId, destinationRow: destinationRow, index: index)
        fieldController.clearPressed()
        fieldController.clearDragAim()

        // Плавно возвращаем фокус всем строкам синхронно с полётом карточки в слот
        withAnimation(reduceMotion ? nil : .spring(duration: 0.30, bounce: 0.12)) {
            targetRowId = destinationRow
            targetIndex = index
            isDragging = false
            isLanding = true
        }

        overlayModel.beginLanding(
            to: targetCenter,
            reduceMotion: reduceMotion,
            onTouchdown: {
                guard landingGeneration == generation else { return }
                if triggerTouchdownHaptic {
                    UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.88)
                    if !reduceMotion {
                        fieldController.triggerLandingRecoil(
                            otherMediaIds: otherMediaIds(in: destinationRow),
                            landedIndex: index,
                            columnsCount: columnsCount
                        )
                    }
                }
            },
            onComplete: {
                guard landingGeneration == generation else { return }
                landingWatchdogTask?.cancel()
                landingWatchdogTask = nil
                pendingLanding = nil
                finalizeCommit(mediaId: mediaId, destinationRow: destinationRow, index: index)
            }
        )

        // Защитный таймер на крайний случай системного прерывания
        landingWatchdogTask?.cancel()
        if pendingLanding != nil {
            landingWatchdogTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 720_000_000)
                guard !Task.isCancelled, landingGeneration == generation, let pending = pendingLanding else { return }
                pendingLanding = nil
                finalizeCommit(mediaId: pending.mediaId, destinationRow: pending.destinationRow, index: pending.index)
            }
        }
    }

    private func flushPendingLandingIfNeeded() {
        landingWatchdogTask?.cancel()
        landingWatchdogTask = nil
        guard let pending = pendingLanding else { return }
        landingGeneration += 1
        pendingLanding = nil
        finalizeCommit(mediaId: pending.mediaId, destinationRow: pending.destinationRow, index: pending.index)
    }

    private func finalizeCommit(mediaId: String, destinationRow: String, index: Int) {
        dragSessionId += 1
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            TierBoardPolicy.move(mediaId, to: destinationRow, at: index, rows: &rows, unranked: &unranked)
            activeDraggedItem = nil
            draggedFromRowId = nil
            targetRowId = nil
            isDragging = false
            isLanding = false
            isDraggingActive = false
            overlayModel.reset()
        }
    }

    private func cancelDragImmediately() {
        dragSessionId += 1
        landingWatchdogTask?.cancel()
        landingWatchdogTask = nil
        fieldController.resetAll()
        if let pending = pendingLanding {
            landingGeneration += 1
            pendingLanding = nil
            finalizeCommit(mediaId: pending.mediaId, destinationRow: pending.destinationRow, index: pending.index)
            return
        }
        guard isDragging || isLanding || activeDraggedItem != nil || overlayModel.isVisible else {
            overlayModel.reset()
            return
        }
        landingGeneration += 1
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            activeDraggedItem = nil
            draggedFromRowId = nil
            targetRowId = nil
            isDragging = false
            isLanding = false
            isDraggingActive = false
            overlayModel.reset()
        }
    }

    // MARK: - Точный аналитический расчёт центра целевого слота (не зависит от промежуточных кадров)

    private func rowOrderIndex(for rowId: String?) -> Int {
        guard let rowId else { return 0 }
        if let idx = rows.firstIndex(where: { $0.id == rowId }) {
            return idx
        }
        return rows.count
    }

    private func restingSlotCount(for rowId: String, targetRow: String, draggedId: String?) -> Int {
        let sourceItems: [TierListItem] = {
            if rowId == TierBoardPolicy.pool { return unranked }
            return rows.first(where: { $0.id == rowId })?.items ?? []
        }()
        let otherCount = draggedId.map { id in
            sourceItems.filter { $0.mediaId != id }.count
        } ?? sourceItems.count
        return otherCount + (targetRow == rowId ? 1 : 0)
    }

    private func slotLocalCenter(rowId: String, index: Int) -> CGPoint {
        let stepX = posterWidth + itemSpacing
        let stepY = posterHeight + itemSpacing
        let col = index % columnsCount
        let line = index / columnsCount

        let x = gridLeadingX + CGFloat(col) * stepX + posterWidth * 0.5
        let draggedId = activeDraggedItem?.mediaId

        var cursorY: CGFloat = 0
        for (idx, row) in rows.enumerated() {
            let slotCount = restingSlotCount(for: row.id, targetRow: rowId, draggedId: draggedId)
            let rowGridH = gridHeight(forSlotCount: slotCount)
            if row.id == rowId {
                let y = cursorY + rowInnerPadding + CGFloat(line) * stepY + posterHeight * 0.5
                return CGPoint(x: x, y: y)
            }
            cursorY += rowGridH + rowInnerPadding * 2
            if idx < rows.count - 1 {
                cursorY += rowSpacing
            }
        }

        if !rows.isEmpty {
            cursorY += rowSpacing
        }
        cursorY += poolTopPadding + poolHeaderHeight + poolHeaderSpacing
        let y = cursorY + rowInnerPadding + CGFloat(line) * stepY + posterHeight * 0.5
        return CGPoint(x: x, y: y)
    }

    // MARK: - Симметричный hit-test по строкам и колонкам (одинаковый триггер во все 4 стороны)

    private func findTargetRow(at aimPoint: CGPoint) -> String? {
        guard !rowGeometries.isEmpty else { return targetRowId ?? rows.first?.id ?? TierBoardPolicy.pool }

        // Симметричный гистерезис ±4pt вокруг текущей строки (при зазоре 10pt между строками)
        if let currentId = targetRowId,
           let currentRow = rowGeometries.first(where: { $0.rowId == currentId }),
           aimPoint.y >= currentRow.frame.minY - 4,
           aimPoint.y <= currentRow.frame.maxY + 4 {
            return currentId
        }

        if let exact = rowGeometries.first(where: { aimPoint.y >= $0.frame.minY && aimPoint.y <= $0.frame.maxY }) {
            return exact.rowId
        }

        return rowGeometries.min(by: {
            abs($0.frame.midY - aimPoint.y) < abs($1.frame.midY - aimPoint.y)
        })?.rowId
    }

    private func findTargetIndex(in rowId: String, at aimPoint: CGPoint) -> Int {
        let sourceItems: [TierListItem] = {
            if rowId == TierBoardPolicy.pool { return unranked }
            return rows.first(where: { $0.id == rowId })?.items ?? []
        }()
        let otherCount = sourceItems.filter { $0.mediaId != activeDraggedItem?.mediaId }.count
        guard otherCount > 0 else { return 0 }

        guard let gridFrame = gridGeometries.first(where: { $0.rowId == rowId })?.frame,
              gridFrame.width > 1 else {
            return otherCount
        }

        let stepX = posterWidth + itemSpacing
        let stepY = posterHeight + itemSpacing
        let localX = aimPoint.x - gridFrame.minX
        let localY = aimPoint.y - gridFrame.minY
        let halfGap = itemSpacing * 0.5
        let maxLine = otherCount / columnsCount

        // Симметричный гистерезис ±5pt: одинаковая дистанция переключения влево, вправо, вверх и вниз
        if targetRowId == rowId {
            let currentIdx = min(otherCount, max(0, targetIndex))
            let curCol = currentIdx % columnsCount
            let curLine = currentIdx / columnsCount
            let deadband: CGFloat = 5
            let minX = CGFloat(curCol) * stepX - halfGap - deadband
            let maxX = CGFloat(curCol + 1) * stepX - halfGap + deadband
            let minY = CGFloat(curLine) * stepY - halfGap - deadband
            let maxY = CGFloat(curLine + 1) * stepY - halfGap + deadband

            let maxColOnCurLine = (curLine == maxLine) ? (otherCount % columnsCount) : (columnsCount - 1)
            let withinX = (curCol == 0 ? true : localX >= minX) &&
                          (curCol >= maxColOnCurLine ? true : localX <= maxX)
            let withinY = (curLine == 0 ? true : localY >= minY) &&
                          (curLine >= maxLine ? true : localY <= maxY)
            if withinX && withinY {
                return currentIdx
            }
        }

        // Точная граница по центру зазора между карточками (100% симметрия влево/вправо и вверх/вниз)
        let line = min(maxLine, max(0, Int(floor((localY + halfGap) / stepY))))
        let rawCol = Int(floor((localX + halfGap) / stepX))
        let maxColOnLine = (line == maxLine) ? (otherCount % columnsCount) : (columnsCount - 1)
        let col = min(maxColOnLine, max(0, rawCol))

        let rawIndex = line * columnsCount + col
        return min(otherCount, max(0, rawIndex))
    }

    private func otherMediaIds(in rowId: String) -> [String] {
        let sourceItems: [TierListItem] = {
            if rowId == TierBoardPolicy.pool { return unranked }
            return rows.first(where: { $0.id == rowId })?.items ?? []
        }()
        guard let draggedId = activeDraggedItem?.mediaId else {
            return sourceItems.map(\.mediaId)
        }
        return sourceItems.compactMap { $0.mediaId == draggedId ? nil : $0.mediaId }
    }

    private func currentIndex(for mediaId: String, in rowId: String) -> Int? {
        if rowId == TierBoardPolicy.pool {
            return unranked.firstIndex(where: { $0.mediaId == mediaId })
        }
        return rows.first(where: { $0.id == rowId })?.items.firstIndex(where: { $0.mediaId == mediaId })
    }
}

// MARK: - Плавный аппаратный автоскролл экрана на базе CADisplayLink

private final class TierListDisplayLinkProxy: NSObject {
    private weak var target: TierListAutoScroller?

    init(target: TierListAutoScroller) {
        self.target = target
        super.init()
    }

    @objc func handleTick(_ link: CADisplayLink) {
        target?.handleDisplayLink(link)
    }
}

final class TierListAutoScroller {
    private weak var scrollView: UIScrollView?
    private var displayLink: CADisplayLink?
    private var proxy: TierListDisplayLinkProxy?
    private var touchPointInWindow: CGPoint = .zero
    private weak var window: UIWindow?
    private var onTick: (() -> Void)?

    func start(scrollView: UIScrollView, onTick: @escaping () -> Void) {
        stop()
        self.scrollView = scrollView
        self.onTick = onTick

        let proxy = TierListDisplayLinkProxy(target: self)
        self.proxy = proxy
        let link = CADisplayLink(target: proxy, selector: #selector(TierListDisplayLinkProxy.handleTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    func updateTouch(pointInWindow: CGPoint, window: UIWindow?) {
        self.touchPointInWindow = pointInWindow
        if self.window == nil {
            self.window = window
        }
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        proxy = nil
        scrollView = nil
        window = nil
        onTick = nil
        touchPointInWindow = .zero
    }

    func handleDisplayLink(_ link: CADisplayLink) {
        guard let scrollView = scrollView, touchPointInWindow != .zero else { return }
        guard let window = window ?? scrollView.window else { return }

        let visible = scrollView.convert(scrollView.bounds, to: window).intersection(window.bounds)
        let safeTop = max(window.safeAreaInsets.top, visible.minY)
        let safeBottom = max(window.safeAreaInsets.bottom, window.bounds.maxY - visible.maxY)
        let windowBounds = window.bounds

        let topBarThreshold: CGFloat = max(safeTop + 44.0, 90.0)
        let topAutoScrollZone: CGFloat = topBarThreshold + 105.0

        let bottomBarThreshold: CGFloat = max(windowBounds.height - safeBottom - 20.0, 200.0)
        let bottomAutoScrollZone: CGFloat = bottomBarThreshold - 105.0

        let touchY = touchPointInWindow.y
        var velocity: CGFloat = 0.0

        if touchY < topAutoScrollZone {
            let distance: CGFloat = topAutoScrollZone - touchY
            let progress: CGFloat = min(1.0, max(0.0, distance / 105.0))
            velocity = -(140.0 + 500.0 * progress)
        } else if touchY > bottomAutoScrollZone {
            let distance: CGFloat = touchY - bottomAutoScrollZone
            let progress: CGFloat = min(1.0, max(0.0, distance / 105.0))
            velocity = (140.0 + 500.0 * progress)
        }

        guard velocity != 0.0 else { return }

        let rawDt: Double = link.targetTimestamp - link.timestamp
        let clampedDt: Double = min(max(rawDt, 1.0 / 120.0), 1.0 / 30.0)
        let step: CGFloat = velocity * CGFloat(clampedDt)

        let minOffset: CGFloat = -scrollView.adjustedContentInset.top
        let maxOffset: CGFloat = max(minOffset, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)

        let currentOffset: CGFloat = scrollView.contentOffset.y
        let newOffset: CGFloat = min(max(currentOffset + step, minOffset), maxOffset)

        if abs(newOffset - currentOffset) > 0.1 {
            scrollView.contentOffset.y = newOffset
            onTick?()
        }
    }
}

// MARK: - Неблокирующий наблюдатель касания для упругого «вдавливания» до отрыва

private final class TouchDownTrackerGestureRecognizer: UIGestureRecognizer {
    var onTouchDown: ((CGPoint) -> Void)?
    var onTouchUp: (() -> Void)?

    private var initialWindowPoint: CGPoint?
    private var isPressing = false
    private let maxMovement: CGFloat = 10

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard touches.count == 1, let touch = touches.first, let window = view?.window else {
            endPressIfNeeded()
            state = .failed
            return
        }
        let point = touch.location(in: window)
        initialWindowPoint = point
        isPressing = true
        onTouchDown?(point)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard isPressing, let touch = touches.first, let start = initialWindowPoint, let window = view?.window else { return }
        let point = touch.location(in: window)
        if hypot(point.x - start.x, point.y - start.y) > maxMovement {
            endPressIfNeeded()
            state = .failed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        endPressIfNeeded()
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        endPressIfNeeded()
        state = .failed
    }

    override func reset() {
        super.reset()
        endPressIfNeeded()
        initialWindowPoint = nil
    }

    private func endPressIfNeeded() {
        guard isPressing else { return }
        isPressing = false
        onTouchUp?()
    }
}

// MARK: - Единый UIKit-распознаватель перетаскивания с синхронным чтением координат доски

private struct BoardDragGestureHost: UIViewRepresentable {
    var onHitTestItem: (CGPoint) -> (TierListItem, String, CGRect)?
    var onTouchDown: (CGPoint) -> Void
    var onTouchUp: () -> Void
    var onLift: (TierListItem, String, CGRect, CGPoint, CGPoint?) -> Void
    var onMove: (CGPoint, CGPoint?) -> Void
    var onDrop: () -> Void
    var onCancel: () -> Void

    func makeUIView(context: Context) -> BoardDragAnchorView {
        let view = BoardDragAnchorView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onAttachToWindow = { [weak coordinator = context.coordinator] anchor in
            coordinator?.attachIfNeeded(from: anchor)
        }
        return view
    }

    func updateUIView(_ uiView: BoardDragAnchorView, context: Context) {
        context.coordinator.onHitTestItem = onHitTestItem
        context.coordinator.onTouchDown = onTouchDown
        context.coordinator.onTouchUp = onTouchUp
        context.coordinator.onLift = onLift
        context.coordinator.onMove = onMove
        context.coordinator.onDrop = onDrop
        context.coordinator.onCancel = onCancel
        context.coordinator.attachIfNeeded(from: uiView)
    }

    static func dismantleUIView(_ uiView: BoardDragAnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onHitTestItem: onHitTestItem,
            onTouchDown: onTouchDown,
            onTouchUp: onTouchUp,
            onLift: onLift,
            onMove: onMove,
            onDrop: onDrop,
            onCancel: onCancel
        )
    }

    final class BoardDragAnchorView: UIView {
        var onAttachToWindow: ((UIView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                onAttachToWindow?(self)
            }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onHitTestItem: (CGPoint) -> (TierListItem, String, CGRect)?
        var onTouchDown: (CGPoint) -> Void
        var onTouchUp: () -> Void
        var onLift: (TierListItem, String, CGRect, CGPoint, CGPoint?) -> Void
        var onMove: (CGPoint, CGPoint?) -> Void
        var onDrop: () -> Void
        var onCancel: () -> Void

        private weak var anchorView: UIView?
        private weak var attachedScrollView: UIScrollView?
        private weak var cachedWindow: UIWindow?
        private var recognizer: UILongPressGestureRecognizer?
        private var touchDownRecognizer: TouchDownTrackerGestureRecognizer?
        private var pendingHit: (TierListItem, String, CGRect)?
        private(set) var isDraggingActive = false
        private let autoScroller = TierListAutoScroller()
        private var lastWindowPoint: CGPoint = .zero
        private var inactiveObserver: NSObjectProtocol?

        init(
            onHitTestItem: @escaping (CGPoint) -> (TierListItem, String, CGRect)?,
            onTouchDown: @escaping (CGPoint) -> Void,
            onTouchUp: @escaping () -> Void,
            onLift: @escaping (TierListItem, String, CGRect, CGPoint, CGPoint?) -> Void,
            onMove: @escaping (CGPoint, CGPoint?) -> Void,
            onDrop: @escaping () -> Void,
            onCancel: @escaping () -> Void
        ) {
            self.onHitTestItem = onHitTestItem
            self.onTouchDown = onTouchDown
            self.onTouchUp = onTouchUp
            self.onLift = onLift
            self.onMove = onMove
            self.onDrop = onDrop
            self.onCancel = onCancel
            super.init()
            inactiveObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.cancelInteraction()
            }
        }

        deinit {
            if let inactiveObserver { NotificationCenter.default.removeObserver(inactiveObserver) }
            autoScroller.stop()
            let scroll = attachedScrollView
            let rec = recognizer
            let touchRec = touchDownRecognizer
            let wasDragging = isDraggingActive
            let cancelBlock = onCancel
            let touchUpBlock = onTouchUp
            DispatchQueue.main.async {
                if let rec { scroll?.removeGestureRecognizer(rec) }
                if let touchRec { scroll?.removeGestureRecognizer(touchRec) }
                scroll?.panGestureRecognizer.isEnabled = true
                touchUpBlock()
                if wasDragging { cancelBlock() }
            }
        }

        func attachIfNeeded(from anchor: UIView) {
            self.anchorView = anchor
            guard let scrollView = anchor.findParentScrollView() else { return }
            if attachedScrollView === scrollView, recognizer != nil, touchDownRecognizer != nil { return }
            detach()

            let rec = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            rec.minimumPressDuration = 0.18
            rec.allowableMovement = 10
            rec.cancelsTouchesInView = true
            rec.delegate = self
            scrollView.addGestureRecognizer(rec)

            let touchRec = TouchDownTrackerGestureRecognizer(target: nil, action: nil)
            touchRec.delegate = self
            touchRec.onTouchDown = { [weak self] point in
                self?.onTouchDown(point)
            }
            touchRec.onTouchUp = { [weak self] in
                self?.onTouchUp()
            }
            scrollView.addGestureRecognizer(touchRec)

            self.anchorView = anchor
            self.attachedScrollView = scrollView
            self.recognizer = rec
            self.touchDownRecognizer = touchRec
        }

        func detach() {
            cancelInteraction()
            if let rec = recognizer, let scroll = attachedScrollView {
                scroll.removeGestureRecognizer(rec)
            }
            if let touchRec = touchDownRecognizer, let scroll = attachedScrollView {
                scroll.removeGestureRecognizer(touchRec)
            }
            recognizer = nil
            touchDownRecognizer = nil
            attachedScrollView = nil
            anchorView = nil
        }

        func cancelInteraction() {
            autoScroller.stop()
            attachedScrollView?.panGestureRecognizer.isEnabled = true
            pendingHit = nil
            onTouchUp()
            guard isDraggingActive else { return }
            isDraggingActive = false
            let cancel = onCancel
            DispatchQueue.main.async { cancel() }
        }

        private func finishDrag(cancelled: Bool) {
            guard isDraggingActive else { return }
            isDraggingActive = false
            pendingHit = nil
            autoScroller.stop()
            attachedScrollView?.panGestureRecognizer.isEnabled = true
            if cancelled {
                onCancel()
            } else {
                onDrop()
            }
        }

        private func liveBoardOrigin(in window: UIWindow) -> CGPoint? {
            guard let anchor = anchorView, anchor.window != nil else { return nil }
            return anchor.convert(.zero, to: window)
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === touchDownRecognizer {
                return true
            }
            guard let window = attachedScrollView?.window ?? activeKeyWindow() else { return false }
            let windowPoint = gestureRecognizer.location(in: window)
            if let hit = onHitTestItem(windowPoint) {
                pendingHit = hit
                return true
            }
            pendingHit = nil
            return false
        }

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            let activeWindow = attachedScrollView?.window ?? cachedWindow ?? activeKeyWindow()

            switch gesture.state {
            case .began:
                guard let window = activeWindow else { return }
                let windowPoint = gesture.location(in: window)
                guard let (item, sourceRowId, cardFrame) = pendingHit ?? onHitTestItem(windowPoint) else { return }

                isDraggingActive = true
                cachedWindow = window
                attachedScrollView?.panGestureRecognizer.isEnabled = false
                lastWindowPoint = windowPoint

                if let scrollView = attachedScrollView {
                    autoScroller.start(scrollView: scrollView) { [weak self] in
                        self?.handleAutoScrollTick()
                    }
                    autoScroller.updateTouch(pointInWindow: windowPoint, window: window)
                }

                onLift(item, sourceRowId, cardFrame, windowPoint, liveBoardOrigin(in: window))

            case .changed:
                guard isDraggingActive, let window = activeWindow else { return }
                let windowPoint = gesture.location(in: window)
                lastWindowPoint = windowPoint
                autoScroller.updateTouch(pointInWindow: windowPoint, window: window)
                onMove(windowPoint, liveBoardOrigin(in: window))

            case .ended:
                finishDrag(cancelled: false)

            case .cancelled, .failed:
                finishDrag(cancelled: true)

            default:
                break
            }
        }

        private func handleAutoScrollTick() {
            guard isDraggingActive, let window = attachedScrollView?.window ?? cachedWindow ?? activeKeyWindow() else { return }
            onMove(lastWindowPoint, liveBoardOrigin(in: window))
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if gestureRecognizer === touchDownRecognizer || otherGestureRecognizer === touchDownRecognizer {
                return true
            }
            if gestureRecognizer.state == .began || gestureRecognizer.state == .changed {
                return false
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        private func activeKeyWindow() -> UIWindow? {
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first(where: { $0.isKeyWindow })
        }
    }
}

private extension UIView {
    func findParentScrollView() -> UIScrollView? {
        var current = self.superview
        while let view = current {
            if let scrollView = view as? UIScrollView {
                return scrollView
            }
            current = view.superview
        }
        return nil
    }
}

// MARK: - Системная палитра уровней (Apple Dark Palette)

enum TierRowPalette {
    static let colors: [(name: String, hex: String)] = [
        ("Красный", "FF453A"), ("Оранжевый", "FF9F0A"), ("Жёлтый", "FFD60A"),
        ("Зелёный", "30D158"), ("Мятный", "66D4CF"), ("Бирюзовый", "64D2FF"),
        ("Голубой", "0A84FF"), ("Синий", "5E5CE6"), ("Фиолетовый", "BF5AF2"),
        ("Розовый", "FF375F"), ("Коричневый", "AC8E68"), ("Серый", "8E8E93")
    ]

    /// Ранее опубликованные тир-листы в базе хранят блеклые пастельные hex-коды старой палитры.
    /// Проецируем их на насыщенные цвета Apple Dark Palette при рендеринге, чтобы старые
    /// опубликованные списки выглядели так же ярко и сочно, как новые в редакторе.
    private static let legacyPastelMap: [String: String] = [
        "FF7F7F": "FF453A",
        "FFBF7F": "FF9F0A",
        "FFDF7F": "FFD60A",
        "FFFF7F": "30D158",
        "BFFF7F": "0A84FF",
        "7FFF7F": "30D158",
        "7FFFFF": "64D2FF",
        "7FBFFF": "0A84FF",
        "7F7FFF": "5E5CE6",
        "BF7FFF": "BF5AF2",
        "FF7FFF": "FF375F",
        "BFBFBF": "8E8E93"
    ]

    static func displayHex(for hex: String) -> String {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).uppercased()
        return legacyPastelMap[cleaned] ?? cleaned
    }
}
