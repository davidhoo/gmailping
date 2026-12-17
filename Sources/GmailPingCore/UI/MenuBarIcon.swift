import AppKit

public struct MenuBarIcon {
    public static let envelopeSize = NSSize(width: 18, height: 18)
    public static let unreadBadgeHeight: CGFloat = 22

    /// Same blue as the unread sample: the outline envelope, not a different glyph.
    public static let unreadEnvelopeColor = NSColor(srgbRed: 16.0 / 255.0, green: 108.0 / 255.0, blue: 1, alpha: 1)

    public static func makeEnvelopeIcon() -> NSImage {
        let image = NSImage(size: envelopeSize, flipped: false) { rect in
            drawEnvelope(in: rect, color: .black)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Dark capsule shown while unread mail is waiting. The envelope is the same
    /// outline as the idle icon, drawn in blue. The count is part of the image so
    /// it stays white on the capsule.
    public static func makeUnreadBadge(countText: String) -> NSImage {
        let label = countText.trimmingCharacters(in: .whitespacesAndNewlines)
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white
        ]
        let textSize = label.isEmpty ? NSSize.zero : (label as NSString).size(withAttributes: attributes)
        let paddingX: CGFloat = 7
        let gap: CGFloat = label.isEmpty ? 0 : 5
        let width = max(unreadBadgeHeight, (paddingX + envelopeSize.width + gap + ceil(textSize.width) + paddingX).rounded(.up))
        let size = NSSize(width: width, height: unreadBadgeHeight)
        let background = NSColor(srgbRed: 18.0 / 255.0, green: 28.0 / 255.0, blue: 30.0 / 255.0, alpha: 1)

        // Finished pixels. A drawing handler is executed again by the status item,
        // which recolors a live symbol; this bitmap keeps the blue stroke.
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, Int((size.width * scale).rounded())),
            pixelsHigh: max(1, Int((size.height * scale).rounded())),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

        let rect = NSRect(origin: .zero, size: size)
        let pill = rect.insetBy(dx: 0.25, dy: 1)
        let path = NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2)
        background.setFill()
        path.fill()

        let iconRect = NSRect(
            x: rect.minX + paddingX,
            y: rect.minY + (rect.height - envelopeSize.height) / 2,
            width: envelopeSize.width,
            height: envelopeSize.height
        )
        drawEnvelope(in: iconRect, color: unreadEnvelopeColor)

        if !label.isEmpty {
            let textRect = NSRect(
                x: iconRect.maxX + gap,
                y: rect.minY + (rect.height - textSize.height) / 2 - 0.5,
                width: ceil(textSize.width),
                height: textSize.height
            )
            (label as NSString).draw(in: textRect, withAttributes: attributes)
        }
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: size)
        image.addRepresentation(rep)
        image.isTemplate = false
        return image
    }

    private static func drawEnvelope(in rect: NSRect, color: NSColor) {
        let insetRect = rect.insetBy(dx: 1.5, dy: 3.0)
        let path = NSBezierPath(roundedRect: insetRect, xRadius: 2.0, yRadius: 2.0)
        path.lineWidth = 1.3
        color.setStroke()
        path.stroke()

        let flapPath = NSBezierPath()
        flapPath.lineWidth = 1.2
        flapPath.move(to: NSPoint(x: insetRect.minX, y: insetRect.maxY))
        flapPath.line(to: NSPoint(x: insetRect.midX, y: insetRect.midY + 0.5))
        flapPath.line(to: NSPoint(x: insetRect.maxX, y: insetRect.maxY))
        flapPath.stroke()
    }
}
