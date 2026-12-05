import SwiftUI

/// The app's mark beside its name: a monochrome cyber-octopus, the in-app echo of the app icon
/// (docs/design/app-icon/octopus-a-small.svg). A head with two eye holes and four circuit-trace
/// tentacles, drawn in the current foreground style (the accent where the app shows it).
struct BrandMark: View {
    var body: some View {
        ZStack {
            Head().fill(style: FillStyle(eoFill: true))
            Traces()
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }

    /// Maps a point in the 100 by 100 design space into `rect`.
    nonisolated static func point(_ x: CGFloat, _ y: CGFloat, in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX + x / 100 * rect.width, y: rect.minY + y / 100 * rect.height)
    }

    /// The domed head, with the eyes cut out (fill it even-odd).
    struct Head: Shape {
        /// Eye centres in the design space.
        static let eyes = [CGPoint(x: 39, y: 30), CGPoint(x: 61, y: 30)]
        static let eyeRadius: CGFloat = 8

        func path(in rect: CGRect) -> Path {
            let p = { (x: CGFloat, y: CGFloat) in BrandMark.point(x, y, in: rect) }
            var path = Path()
            path.move(to: p(22, 48))
            path.addCurve(to: p(50, 4), control1: p(20, 20), control2: p(34, 4))
            path.addCurve(to: p(78, 48), control1: p(66, 4), control2: p(80, 20))
            path.addQuadCurve(to: p(22, 48), control: p(50, 42))
            path.closeSubpath()
            for eye in Self.eyes {
                let corner = p(eye.x - Self.eyeRadius, eye.y - Self.eyeRadius)
                let far = p(eye.x + Self.eyeRadius, eye.y + Self.eyeRadius)
                path.addEllipse(in: CGRect(x: corner.x, y: corner.y, width: far.x - corner.x, height: far.y - corner.y))
            }
            return path
        }
    }

    /// Four tentacles as circuit traces: straight runs with 45-degree bends, as a filled outline.
    struct Traces: Shape {
        static let runs: [[CGPoint]] = [
            [CGPoint(x: 28, y: 52), CGPoint(x: 14, y: 66), CGPoint(x: 14, y: 92)],
            [CGPoint(x: 41, y: 52), CGPoint(x: 41, y: 94)],
            [CGPoint(x: 59, y: 52), CGPoint(x: 59, y: 94)],
            [CGPoint(x: 72, y: 52), CGPoint(x: 86, y: 66), CGPoint(x: 86, y: 92)],
        ]

        func path(in rect: CGRect) -> Path {
            var centreLines = Path()
            for run in Self.runs {
                centreLines.addLines(run.map { BrandMark.point($0.x, $0.y, in: rect) })
            }
            let width = rect.width * 0.09
            return centreLines.strokedPath(StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
        }
    }
}
