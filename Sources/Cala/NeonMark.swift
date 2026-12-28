import SwiftUI

struct NeonMark: View {
    var size: CGFloat = 14

    var body: some View {
        NeonCenterline()
            .stroke(.foreground, style: StrokeStyle(lineWidth: size * 1.25 / 14, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct NeonCenterline: Shape {
    func path(in rect: CGRect) -> Path {
        // Trace the midpoints between the inner and outer edges of the Neon mark's 64 × 64 artwork.
        let scale = min(rect.width, rect.height) / 64
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.midX + (x - 31.5) * scale, y: rect.midY + (y - 31.78) * scale)
        }

        var path = Path()
        path.move(to: point(34.56, 59.70))
        path.addLine(to: point(3.86, 59.70))
        path.addLine(to: point(3.86, 3.86))
        path.addLine(to: point(59.14, 3.87))
        path.addLine(to: point(59.14, 55.30))
        path.addLine(to: point(34.56, 33.79))
        path.closeSubpath()
        return path
    }
}
