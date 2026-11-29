import AppKit

@testable import ChkIcon

/// Test helpers: rasterise the real NSImage the menu bar gets, read alpha, tint like a template.
enum Raster {
    /// The menu-bar image drawn into a `px` × `px` bitmap (the image is 18 pt; `px` = pt × backing scale).
    static func rep(_ state: ChkIcon.State, px: Int) -> NSBitmapImageRep {
        let image = ChkIcon.menuBarImage(state)
        return ChkIcon.bitmap(pixels: px) { _ in image.draw(in: NSRect(x: 0, y: 0, width: px, height: px)) }
    }

    /// Alpha 0...255 at a point of the 18 pt grid (y down) of a bitmap that covers the grid.
    static func alpha(_ rep: NSBitmapImageRep, x: CGFloat, y: CGFloat) -> Int {
        let s = CGFloat(rep.pixelsWide) / 18
        let px = min(max(Int(x * s), 0), rep.pixelsWide - 1)
        let py = min(max(Int(y * s), 0), rep.pixelsHigh - 1)
        return Int(rep.bitmapData![py * rep.bytesPerRow + px * 4 + 3])  // bitmap rows run top down
    }

    static func alphas(_ rep: NSBitmapImageRep) -> [UInt8] {
        var a: [UInt8] = []
        for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide { a.append(rep.bitmapData![y * rep.bytesPerRow + x * 4 + 3]) } }
        return a
    }

    /// A template tinted over a menu-bar background: `ink` at `inkAlpha` over `bg`, per pixel alpha of the glyph.
    static func composite(_ glyph: NSBitmapImageRep, bg: (Double, Double, Double), ink: (Double, Double, Double), inkAlpha: Double) -> NSBitmapImageRep {
        let out = ChkIcon.bitmap(pixels: glyph.pixelsWide) { _ in }
        let w = glyph.pixelsWide
        for y in 0..<glyph.pixelsHigh {
            for x in 0..<w {
                let a = Double(glyph.bitmapData![y * glyph.bytesPerRow + x * 4 + 3]) / 255 * inkAlpha
                let o = y * out.bytesPerRow + x * 4
                out.bitmapData![o] = UInt8((bg.0 * (1 - a) + ink.0 * a) * 255)
                out.bitmapData![o + 1] = UInt8((bg.1 * (1 - a) + ink.1 * a) * 255)
                out.bitmapData![o + 2] = UInt8((bg.2 * (1 - a) + ink.2 * a) * 255)
                out.bitmapData![o + 3] = 255
            }
        }
        return out
    }

    /// Nearest-neighbour zoom.
    static func zoom(_ rep: NSBitmapImageRep, _ k: Int) -> NSBitmapImageRep {
        let out = ChkIcon.bitmap(pixels: rep.pixelsWide * k) { _ in }
        for y in 0..<out.pixelsHigh {
            for x in 0..<out.pixelsWide {
                let s = (y / k) * rep.bytesPerRow + (x / k) * 4
                let o = y * out.bytesPerRow + x * 4
                for c in 0..<4 { out.bitmapData![o + c] = rep.bitmapData![s + c] }
            }
        }
        return out
    }

    /// Places reps on a sheet (row major, left to right) with a margin; the sheet is as large as its content.
    static func sheet(_ rows: [[NSBitmapImageRep]], margin: Int = 12, bg: UInt8 = 128) -> NSBitmapImageRep {
        let width = rows.map { $0.reduce(margin) { $0 + $1.pixelsWide + margin } }.max() ?? 0
        let height = rows.reduce(margin) { $0 + ($1.map(\.pixelsHigh).max() ?? 0) + margin }
        let out = bitmap(width: width, height: height)
        for y in 0..<height { for x in 0..<width {
            let o = y * out.bytesPerRow + x * 4
            out.bitmapData![o] = bg; out.bitmapData![o + 1] = bg; out.bitmapData![o + 2] = bg; out.bitmapData![o + 3] = 255
        } }
        var y0 = margin
        for row in rows {
            var x0 = margin
            for r in row {
                for y in 0..<r.pixelsHigh { for x in 0..<r.pixelsWide {
                    let s = y * r.bytesPerRow + x * 4, o = (y0 + y) * out.bytesPerRow + (x0 + x) * 4
                    for c in 0..<4 { out.bitmapData![o + c] = r.bitmapData![s + c] }
                } }
                x0 += r.pixelsWide + margin
            }
            y0 += (row.map(\.pixelsHigh).max() ?? 0) + margin
        }
        return out
    }

    static func bitmap(width: Int, height: Int) -> NSBitmapImageRep {
        NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    }
}
