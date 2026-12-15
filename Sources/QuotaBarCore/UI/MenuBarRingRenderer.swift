import AppKit
import CoreGraphics

public struct RingItem: Equatable, Sendable {
    public let letter: String
    public let remainingPercent: Double?
    public let severity: QuotaSeverity?
    public let hasError: Bool

    public init(
        letter: String,
        remainingPercent: Double?,
        severity: QuotaSeverity?,
        hasError: Bool
    ) {
        self.letter = letter
        self.remainingPercent = remainingPercent
        self.severity = severity
        self.hasError = hasError
    }
}

public enum MenuBarRingRenderer {
    private static let canvasHeight: CGFloat = 22
    private static let ringDiameter: CGFloat = 16
    private static let strokeWidth: CGFloat = 2.2
    private static let horizontalPadding: CGFloat = 4
    private static let ringToLabelGap: CGFloat = 4
    private static let minLabelWidth: CGFloat = 20

    public static func render(
        claude: RingItem,
        antigravity: RingItem,
        showPercentage: Bool,
        isDarkAppearance: Bool,
        scale: CGFloat = 2.0
    ) -> NSImage {
        let effectiveScale = max(scale, 1.0)
        let unitSpacing: CGFloat = showPercentage ? 8 : 6

        let claudeLabel = showPercentage
            ? makePercentageLabel(for: claude, isDarkAppearance: isDarkAppearance)
            : nil
        let antigravityLabel = showPercentage
            ? makePercentageLabel(for: antigravity, isDarkAppearance: isDarkAppearance)
            : nil

        let claudeUnitWidth = unitWidth(label: claudeLabel)
        let antigravityUnitWidth = unitWidth(label: antigravityLabel)
        let totalWidth = horizontalPadding * 2 + claudeUnitWidth + unitSpacing + antigravityUnitWidth

        let pixelWidth = max(1, Int((totalWidth * effectiveScale).rounded()))
        let pixelHeight = max(1, Int((canvasHeight * effectiveScale).rounded()))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            let fallback = NSImage(size: NSSize(width: totalWidth, height: canvasHeight))
            fallback.isTemplate = false
            return fallback
        }

        rep.size = NSSize(width: totalWidth, height: canvasHeight)

        NSGraphicsContext.saveGraphicsState()
        if let graphicsContext = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = graphicsContext
            let cgContext = graphicsContext.cgContext

            drawUnit(
                item: claude,
                label: claudeLabel,
                originX: horizontalPadding,
                isDarkAppearance: isDarkAppearance,
                in: cgContext
            )
            drawUnit(
                item: antigravity,
                label: antigravityLabel,
                originX: horizontalPadding + claudeUnitWidth + unitSpacing,
                isDarkAppearance: isDarkAppearance,
                in: cgContext
            )
        }
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: NSSize(width: totalWidth, height: canvasHeight))
        image.addRepresentation(rep)
        image.isTemplate = false
        return image
    }

    public static func color(for severity: QuotaSeverity, isDarkAppearance: Bool) -> NSColor {
        switch severity {
        case .normal:
            return isDarkAppearance
                ? NSColor(srgbRed: 0.22, green: 0.85, blue: 0.48, alpha: 1.0)
                : NSColor(srgbRed: 0.11, green: 0.64, blue: 0.29, alpha: 1.0)
        case .warning:
            return isDarkAppearance
                ? NSColor(srgbRed: 1.00, green: 0.66, blue: 0.16, alpha: 1.0)
                : NSColor(srgbRed: 0.88, green: 0.48, blue: 0.04, alpha: 1.0)
        case .critical:
            return isDarkAppearance
                ? NSColor(srgbRed: 1.00, green: 0.33, blue: 0.31, alpha: 1.0)
                : NSColor(srgbRed: 0.84, green: 0.17, blue: 0.17, alpha: 1.0)
        }
    }

    private static func unitWidth(label: NSAttributedString?) -> CGFloat {
        guard let label else {
            return ringDiameter
        }
        let measured = ceil(label.size().width)
        return ringDiameter + ringToLabelGap + max(measured, minLabelWidth)
    }

    private static func drawUnit(
        item: RingItem,
        label: NSAttributedString?,
        originX: CGFloat,
        isDarkAppearance: Bool,
        in cgContext: CGContext
    ) {
        let center = CGPoint(x: originX + ringDiameter / 2, y: canvasHeight / 2)
        let arcRadius = (ringDiameter - strokeWidth) / 2

        let trackColor = trackColor(for: item, isDarkAppearance: isDarkAppearance)
        cgContext.saveGState()
        cgContext.setStrokeColor(trackColor.cgColor)
        cgContext.setLineWidth(strokeWidth)
        cgContext.addEllipse(
            in: CGRect(
                x: center.x - arcRadius,
                y: center.y - arcRadius,
                width: arcRadius * 2,
                height: arcRadius * 2
            )
        )
        cgContext.strokePath()

        if let rawPercent = item.remainingPercent {
            let clamped = clampedPercent(rawPercent)
            if clamped > 0 {
                let severity = item.severity ?? QuotaWindow(remainingPercent: clamped, resetsAt: nil).severity
                let arcColor = color(for: severity, isDarkAppearance: isDarkAppearance)
                let startAngle = CGFloat.pi / 2
                let endAngle = startAngle - (2 * CGFloat.pi * CGFloat(clamped / 100.0))

                cgContext.setStrokeColor(arcColor.cgColor)
                cgContext.setLineWidth(strokeWidth)
                cgContext.setLineCap(.round)
                cgContext.addArc(
                    center: center,
                    radius: arcRadius,
                    startAngle: startAngle,
                    endAngle: endAngle,
                    clockwise: true
                )
                cgContext.strokePath()
            }
        }
        cgContext.restoreGState()

        let glyph = makeCenterGlyph(for: item, isDarkAppearance: isDarkAppearance)
        let glyphSize = glyph.size()
        let glyphPoint = NSPoint(
            x: center.x - glyphSize.width / 2,
            y: center.y - glyphSize.height / 2
        )
        glyph.draw(at: glyphPoint)

        if let label {
            let labelSize = label.size()
            let labelPoint = NSPoint(
                x: originX + ringDiameter + ringToLabelGap,
                y: (canvasHeight - labelSize.height) / 2
            )
            label.draw(at: labelPoint)
        }
    }

    private static func trackColor(for item: RingItem, isDarkAppearance: Bool) -> NSColor {
        if let rawPercent = item.remainingPercent, clampedPercent(rawPercent) == 0 {
            return color(for: .critical, isDarkAppearance: isDarkAppearance)
                .withAlphaComponent(isDarkAppearance ? 0.50 : 0.40)
        }
        if item.remainingPercent == nil && item.hasError {
            return isDarkAppearance
                ? NSColor.white.withAlphaComponent(0.42)
                : NSColor.black.withAlphaComponent(0.35)
        }
        return isDarkAppearance
            ? NSColor.white.withAlphaComponent(0.24)
            : NSColor.black.withAlphaComponent(0.16)
    }

    private static func makeCenterGlyph(
        for item: RingItem,
        isDarkAppearance: Bool
    ) -> NSAttributedString {
        let text: String
        if item.remainingPercent == nil {
            text = item.hasError ? "!" : "–"
        } else {
            text = item.letter
        }

        let baseFont = NSFont.systemFont(ofSize: 8.5, weight: .bold)
        let roundedDescriptor = baseFont.fontDescriptor.withDesign(.rounded)
        let font = roundedDescriptor.flatMap { NSFont(descriptor: $0, size: 8.5) } ?? baseFont

        let textColor: NSColor
        if item.remainingPercent == nil {
            textColor = isDarkAppearance
                ? NSColor.white.withAlphaComponent(0.68)
                : NSColor.black.withAlphaComponent(0.60)
        } else {
            textColor = isDarkAppearance
                ? NSColor.white.withAlphaComponent(0.95)
                : NSColor.black.withAlphaComponent(0.88)
        }

        return NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: textColor,
            ]
        )
    }

    private static func makePercentageLabel(
        for item: RingItem,
        isDarkAppearance: Bool
    ) -> NSAttributedString {
        let text: String
        if let rawPercent = item.remainingPercent {
            text = "\(Int(clampedPercent(rawPercent).rounded()))%"
        } else {
            text = "--"
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        let textColor: NSColor
        if item.remainingPercent == nil {
            textColor = isDarkAppearance
                ? NSColor.white.withAlphaComponent(0.60)
                : NSColor.black.withAlphaComponent(0.55)
        } else {
            textColor = isDarkAppearance
                ? NSColor.white.withAlphaComponent(0.92)
                : NSColor.black.withAlphaComponent(0.85)
        }

        return NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: textColor,
            ]
        )
    }

    private static func clampedPercent(_ value: Double) -> Double {
        guard value.isFinite else {
            return 0
        }
        return min(max(value, 0), 100)
    }
}
