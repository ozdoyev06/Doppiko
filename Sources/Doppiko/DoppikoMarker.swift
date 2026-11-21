import CoreGraphics

/// A speech tab with a separate round contact point. The dark wordmark cuts
/// remain legible at the smallest cursor size and on either desktop appearance.
enum DoppikoMarker {
    static let amber = CGColor(srgbRed: 0.97, green: 0.76, blue: 0.33, alpha: 1)
    static let ink = CGColor(gray: 0.105, alpha: 1)
    static let tab: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 5, y: 4))
        path.addQuadCurve(to: CGPoint(x: 7, y: 3), control: CGPoint(x: 4, y: 2))
        path.addLine(to: CGPoint(x: 13, y: 6))
        path.addLine(to: CGPoint(x: 26, y: 6))
        path.addQuadCurve(to: CGPoint(x: 32, y: 12), control: CGPoint(x: 32, y: 6))
        path.addLine(to: CGPoint(x: 32, y: 20))
        path.addQuadCurve(to: CGPoint(x: 26, y: 26), control: CGPoint(x: 32, y: 26))
        path.addLine(to: CGPoint(x: 13, y: 26))
        path.addQuadCurve(to: CGPoint(x: 7, y: 20), control: CGPoint(x: 7, y: 26))
        path.addLine(to: CGPoint(x: 7, y: 12))
        path.closeSubpath()
        return path
    }()
    static func draw(in context: CGContext) {
        context.setFillColor(amber)
        context.setStrokeColor(ink)
        context.setLineWidth(1.25)
        context.setLineJoin(.round)
        context.addPath(tab)
        context.drawPath(using: .fillStroke)
        context.addEllipse(in: CGRect(x: -2.4, y: -2.4, width: 4.8, height: 4.8))
        context.drawPath(using: .fillStroke)
        context.setFillColor(ink)
        for x in [CGFloat(13), 21] {
            context.addPath(CGPath(roundedRect: CGRect(x: x, y: 12, width: 3.7, height: 8),
                                   cornerWidth: 1.85, cornerHeight: 1.85, transform: nil))
        }
        context.fillPath()
    }
}
