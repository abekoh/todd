import AppKit

extension NSImage {
    /// AIを表すロボット。SF Symbolsにはないので、自分で描く。1色の画像なので、記号と同じように色を付けられる。
    static let robot: NSImage = {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            let transform = NSAffineTransform()
            transform.scaleX(by: rect.width / 16, yBy: rect.height / 16)
            transform.concat()
            NSColor.black.set()

            let lines = NSBezierPath(roundedRect: NSRect(x: 2.7, y: 2.2, width: 10.6, height: 8.6), xRadius: 2.4, yRadius: 2.4)
            lines.move(to: NSPoint(x: 8, y: 10.8))
            lines.line(to: NSPoint(x: 8, y: 13))
            for x in [0.7, 15.3] {
                lines.move(to: NSPoint(x: x, y: 5.2))
                lines.line(to: NSPoint(x: x, y: 7.8))
            }
            lines.lineWidth = 1.3
            lines.lineCapStyle = .round
            lines.stroke()
            for eye in [NSPoint(x: 5.9, y: 6.5), NSPoint(x: 10.1, y: 6.5), NSPoint(x: 8, y: 13.9)] {
                NSBezierPath(ovalIn: NSRect(x: eye.x - 1.2, y: eye.y - 1.2, width: 2.4, height: 2.4)).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "AI"
        return image
    }()
}
