import SwiftUI

struct NeonMark: View {
    var size: CGFloat = 14
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        NeonLogomark().fill(scheme == .dark ? Color.white : Color.black)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct NeonLogomark: Shape {
    func path(in rect: CGRect) -> Path {
        // Both monochrome logomarks at neon.com/brand use this path in a 64 × 64 viewBox.
        var path = Path()
        path.move(to: CGPoint(x: 63, y: 0.0177909))
        path.addLine(to: CGPoint(x: 63, y: 63.5526))
        path.addLine(to: CGPoint(x: 38.4178, y: 42.2501))
        path.addLine(to: CGPoint(x: 38.4178, y: 63.5526))
        path.addLine(to: CGPoint(x: 0, y: 63.5526))
        path.addLine(to: CGPoint(x: 0, y: 0))
        path.closeSubpath()

        path.move(to: CGPoint(x: 7.72251, y: 55.8389))
        path.addLine(to: CGPoint(x: 30.6953, y: 55.8389))
        path.addLine(to: CGPoint(x: 30.6953, y: 25.3238))
        path.addLine(to: CGPoint(x: 55.2779, y: 47.0476))
        path.addLine(to: CGPoint(x: 55.2779, y: 7.72922))
        path.addLine(to: CGPoint(x: 7.72251, y: 7.71559))
        path.closeSubpath()

        let side = min(rect.width, rect.height)
        let scale = side / 64
        return path.applying(CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                               tx: rect.midX - side / 2, ty: rect.midY - side / 2))
    }
}
