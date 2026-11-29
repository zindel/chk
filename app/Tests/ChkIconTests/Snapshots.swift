import AppKit
import Testing

@testable import ChkIcon

/// `make icon-snap` (CHK_ICON_SNAP=<dir>): PNGs of every state, size and background, an app icon strip and a contact
/// sheet. Skipped when the variable is not set; the assertions are in ChkIconTests.
@Suite struct SnapshotTests {
    @Test func writeSnapshots() throws {
        guard let path = ProcessInfo.processInfo.environment["CHK_ICON_SNAP"] else { return }
        let dir = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let backgrounds: [(String, (Double, Double, Double), (Double, Double, Double), Double)] = [
            ("light", (0xEC / 255, 0xEC / 255, 0xEC / 255), (0, 0, 0), 0.85), ("dark", (0x2B / 255, 0x2B / 255, 0x2B / 255), (1, 1, 1), 1.0),
        ]
        var sheetRows: [[NSBitmapImageRep]] = []
        for (bgName, bg, ink, inkAlpha) in backgrounds {
            for (stateName, state, dim) in [("idle", ChkIcon.State.idle, 1.0), ("working", .working, 1.0), ("noax", .noAccessibility, 1.0), ("disabled", .idle, 0.3)] {
                var row: [NSBitmapImageRep] = []
                for size in [16, 18, 22] {
                    for scale in [1, 2] {
                        let px = size * scale
                        let tinted = Raster.composite(Raster.rep(state, px: px), bg: bg, ink: ink, inkAlpha: inkAlpha * dim)
                        try ChkIcon.png(tinted).write(to: dir.appendingPathComponent("\(stateName)-\(size)@\(scale)x-\(bgName).png"))
                        row.append(Raster.zoom(tinted, 8))
                    }
                }
                sheetRows.append(row)
            }
        }
        var appIcons: [NSBitmapImageRep] = []
        for side in [16, 32, 128, 512] {
            let rep = ChkIcon.bitmap(pixels: side) { ChkIcon.drawAppIcon(in: $0, side: CGFloat(side)) }
            try ChkIcon.png(rep).write(to: dir.appendingPathComponent("appicon-\(side).png"))
            if side == 32 || side == 128 { appIcons.append(rep) }
        }
        let large = ChkIcon.largeImage(side: 64)
        var onboarding: [NSBitmapImageRep] = []
        for (name, color) in [("light", NSColor(white: 0.93, alpha: 1)), ("dark", NSColor(white: 0.17, alpha: 1))] {
            let rep = ChkIcon.bitmap(pixels: 128) { ctx in
                color.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
                NSAppearance(named: name == "dark" ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
                    large.draw(in: NSRect(x: 0, y: 0, width: 128, height: 128))
                }
            }
            try ChkIcon.png(rep).write(to: dir.appendingPathComponent("onboarding-\(name).png"))
            onboarding.append(rep)
        }
        sheetRows.append(appIcons + onboarding)  // app icon at 32 and 128, onboarding image (64 pt at @2x) on light and dark
        try ChkIcon.png(Raster.sheet(sheetRows, margin: 16)).write(to: dir.appendingPathComponent("contact-sheet.png"))
    }
}
