import SwiftUI

struct PlaybackArc: Shape {
    static let diameter: CGFloat = 48
    private static let period: TimeInterval = 0.9

    static func rotation(elapsed: TimeInterval, reduceMotion: Bool) -> Double {
        guard !reduceMotion, elapsed.isFinite else { return 0 }
        return max(0, elapsed).truncatingRemainder(dividingBy: period) / period * 360
    }

    let hasArrow: Bool
    var rotationDegrees: Double = 0

    func path(in rect: CGRect) -> Path {
        let size = min(rect.width, rect.height)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = size * (hasArrow ? 0.32 : 0.39)
        var line = Path()
        let start = hasArrow ? -22.0 : -12.0 + rotationDegrees
        let end = hasArrow ? 270.0 : 270.0 + rotationDegrees
        line.addArc(center: center, radius: radius, startAngle: .degrees(start),
                    endAngle: .degrees(end), clockwise: false)
        let stroke = line.strokedPath(StrokeStyle(lineWidth: size * 0.115, lineCap: .round))
        guard hasArrow else { return stroke }

        let x = center.x
        let y = center.y - radius
        var head = Path()
        head.move(to: CGPoint(x: x - size * 0.04, y: y - size * 0.11))
        head.addLine(to: CGPoint(x: x - size * 0.04, y: y + size * 0.11))
        head.addQuadCurve(to: CGPoint(x: x + size * 0.02, y: y + size * 0.14),
                          control: CGPoint(x: x - size * 0.04, y: y + size * 0.18))
        head.addLine(to: CGPoint(x: x + size * 0.18, y: y + size * 0.035))
        head.addQuadCurve(to: CGPoint(x: x + size * 0.18, y: y - size * 0.035),
                          control: CGPoint(x: x + size * 0.23, y: y))
        head.addLine(to: CGPoint(x: x + size * 0.02, y: y - size * 0.14))
        head.addQuadCurve(to: CGPoint(x: x - size * 0.04, y: y - size * 0.11),
                          control: CGPoint(x: x - size * 0.04, y: y - size * 0.18))
        head.closeSubpath()
        return stroke.union(head)
    }
}

// The triangle starts as two joined pieces. They separate into the bars while the
// glass effect and the 80pt hit area keep the same identity and bounds.
struct PlayPauseGlassShape: Shape {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let p = min(1, max(0, progress))
        let size = min(48, rect.width, rect.height)
        // Slightly soften the triangle's outer corners; the two pause bars
        // keep their original radius and dimensions at the end of the morph.
        let outerRounding = 0.075 + 0.015 * (1 - p)
        let left = piece(
            from: [CGPoint(x: 0.14, y: -0.04), CGPoint(x: 0.50, y: 0.18),
                   CGPoint(x: 0.50, y: 0.82), CGPoint(x: 0.14, y: 1.04)],
            to: [CGPoint(x: 0.12, y: 0.04), CGPoint(x: 0.41, y: 0.04),
                 CGPoint(x: 0.41, y: 0.96), CGPoint(x: 0.12, y: 0.96)],
            radii: [outerRounding, 0.075 * p, 0.075 * p, outerRounding],
            progress: p, size: size, in: rect
        )
        let right = piece(
            from: [CGPoint(x: 0.498, y: 0.178), CGPoint(x: 1.01, y: 0.485),
                   CGPoint(x: 1.01, y: 0.515), CGPoint(x: 0.498, y: 0.822)],
            to: [CGPoint(x: 0.59, y: 0.04), CGPoint(x: 0.88, y: 0.04),
                 CGPoint(x: 0.88, y: 0.96), CGPoint(x: 0.59, y: 0.96)],
            radii: [0.075 * p, outerRounding, outerRounding, 0.075 * p],
            progress: p, size: size, in: rect
        )
        return left.union(right)
    }

    private func piece(
        from: [CGPoint], to: [CGPoint], radii: [CGFloat],
        progress: CGFloat, size: CGFloat, in rect: CGRect
    ) -> Path {
        let vertices = zip(from, to).map { pair in
            let (a, b) = pair
            return CGPoint(x: rect.midX + (a.x + (b.x - a.x) * progress - 0.5) * size,
                           y: rect.midY + (a.y + (b.y - a.y) * progress - 0.5) * size)
        }
        var path = Path()
        for i in vertices.indices {
            let corner = vertices[i]
            let previous = vertices[(i + vertices.count - 1) % vertices.count]
            let next = vertices[(i + 1) % vertices.count]
            let incoming = hypot(previous.x - corner.x, previous.y - corner.y)
            let outgoing = hypot(next.x - corner.x, next.y - corner.y)
            let radius = size * radii[i]
            let distance = min(radius, min(incoming, outgoing) * 0.24)
            // The very short vertical edge at the triangle tip must not force
            // an equally tiny rounding on the adjacent long diagonal. Blend
            // back to the existing symmetric corner geometry for Pause.
            let entryDistance = distance + (min(radius, incoming * 0.24) - distance) * (1 - progress)
            let exitDistance = distance + (min(radius, outgoing * 0.24) - distance) * (1 - progress)
            let entry = incoming > 0 ? CGPoint(
                x: corner.x + (previous.x - corner.x) * entryDistance / incoming,
                y: corner.y + (previous.y - corner.y) * entryDistance / incoming
            ) : corner
            let exit = outgoing > 0 ? CGPoint(
                x: corner.x + (next.x - corner.x) * exitDistance / outgoing,
                y: corner.y + (next.y - corner.y) * exitDistance / outgoing
            ) : corner
            if i == 0 { path.move(to: entry) }
            else { path.addLine(to: entry) }
            path.addQuadCurve(to: exit, control: corner)
        }
        path.closeSubpath()
        return path
    }
}
