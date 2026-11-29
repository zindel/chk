import AppKit

/// The menu-bar glyph and the app icon, drawn from `ChkGlyph`'s constant path data.
public enum ChkIcon {
    public enum State: CaseIterable, Sendable {
        case idle, working, noAccessibility
    }

    /// The working state lifts the mark this far (pt on the 18 pt grid) and draws it at `workingMarkAlpha`. The mark has
    /// 0.6 pt of headroom, so the lift stops at 0.3: no ink in the top 0.25 pt row, nothing clipped.
    public static let workingLift: CGFloat = 0.3
    public static let workingMarkAlpha: CGFloat = 0.45

    /// Draws the glyph into a context that already maps the 18 × 18 grid, y down, to the target; `color` is the ink.
    public static func draw(_ state: State, in ctx: CGContext, color: CGColor) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setFillColor(color)
        ctx.addPath(ChkGlyph.c)
        ctx.fillPath()
        switch state {
        case .idle:
            ctx.addPath(ChkGlyph.mark)
            ctx.fillPath()
        case .working:
            ctx.translateBy(x: 0, y: -workingLift)
            ctx.setFillColor(color.copy(alpha: color.alpha * workingMarkAlpha) ?? color)
            ctx.addPath(ChkGlyph.mark)
            ctx.fillPath()
        case .noAccessibility:
            ctx.addPath(ChkGlyph.mark)
            ctx.fillPath()
            // SF-style slash: clear a wider stroke first, so the slash has a gap on both sides
            ctx.setBlendMode(.clear)
            ctx.addPath(ChkGlyph.slashClear)
            ctx.fillPath()
            ctx.setBlendMode(.normal)
            ctx.addPath(ChkGlyph.slash)
            ctx.fillPath()
        }
    }

    /// The menu-bar image: 18 × 18 pt template, resolution independent (the handler runs again at @2x).
    public static func menuBarImage(_ state: State) -> NSImage {
        let image = NSImage(size: NSSize(width: ChkGlyph.grid, height: ChkGlyph.grid), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: rect.width / ChkGlyph.grid, y: rect.height / ChkGlyph.grid)
            draw(state, in: ctx, color: NSColor.black.cgColor)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// The glyph in the label colour, not a template (onboarding window).
    public static func largeImage(side: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: rect.width / ChkGlyph.grid, y: rect.height / ChkGlyph.grid)
            var color = NSColor.labelColor.cgColor
            NSAppearance.currentDrawing().performAsCurrentDrawingAppearance { color = NSColor.labelColor.cgColor }
            draw(.idle, in: ctx, color: color)
            return true
        }
    }

    // MARK: app icon

    /// White glyph on a dark blue gradient squircle-ish rounded square: 824/1024 body, 22 % corner radius.
    public static func drawAppIcon(in ctx: CGContext, side: CGFloat) {
        let k = side / 1024
        let body = CGRect(x: 100 * k, y: 100 * k, width: 824 * k, height: 824 * k)
        let path = CGPath(roundedRect: body, cornerWidth: body.width * 0.22, cornerHeight: body.width * 0.22, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let colors = [CGColor(red: 0.20, green: 0.38, blue: 0.68, alpha: 1), CGColor(red: 0.05, green: 0.12, blue: 0.30, alpha: 1)] as CFArray
        let gradient = CGGradient(colorsSpace: cs, colors: colors, locations: [0, 1])!
        // CoreGraphics default space is y up: the lighter end at the top
        ctx.drawLinearGradient(gradient, start: CGPoint(x: body.midX, y: body.maxY), end: CGPoint(x: body.midX, y: body.minY), options: [])
        ctx.restoreGState()
        // glyph: 65 % of the body tall (the 16.8 pt high glyph on the 18 pt grid), centred on its own bounds (grid
        // point 9, 9); y flipped into the grid's y-down space
        let g = body.width * 0.65 / 16.83
        ctx.saveGState()
        ctx.translateBy(x: body.midX - 9 * g, y: body.midY + 9 * g)
        ctx.scaleBy(x: g, y: -g)
        draw(.idle, in: ctx, color: CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.restoreGState()
    }

    // MARK: rasterising (build step and snapshots)

    public static func bitmap(pixels: Int, _ body: (CGContext) -> Void) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let gc = NSGraphicsContext(bitmapImageRep: rep)!
        let prev = NSGraphicsContext.current
        NSGraphicsContext.current = gc
        body(gc.cgContext)
        NSGraphicsContext.current = prev
        return rep
    }

    public static func png(_ rep: NSBitmapImageRep) -> Data { rep.representation(using: .png, properties: [:])! }

    /// The 10 PNGs of an .iconset (16, 32, 128, 256, 512 at @1x and @2x) in `dir`, ready for `iconutil -c icns`.
    public static func writeIconset(to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for base in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let px = base * scale
                let rep = bitmap(pixels: px) { drawAppIcon(in: $0, side: CGFloat(px)) }
                let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
                try png(rep).write(to: dir.appendingPathComponent(name))
            }
        }
    }
}
