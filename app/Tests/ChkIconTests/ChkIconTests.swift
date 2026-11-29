import AppKit
import Testing

@testable import ChkIcon

@Suite struct GeometryTests {
    let box = CGRect(x: 0, y: 0, width: 18, height: 18)

    @Test func everythingLiesInsideTheGridWithMargin() {
        let inner = box.insetBy(dx: 0.5, dy: 0.5)
        for (name, p) in [("c", ChkGlyph.c), ("mark", ChkGlyph.mark)] {
            let b = p.boundingBoxOfPath
            #expect(inner.contains(b), "\(name) \(b) leaves the grid margin")
        }
    }

    @Test func theMarkClearsTheLetterByAtLeastOnePoint() {
        let gap = ChkGlyph.c.boundingBoxOfPath.minY - ChkGlyph.mark.boundingBoxOfPath.maxY
        #expect(gap >= 1.0, "gap \(gap)")
    }

    @Test func armsAreNotLopsidedAndTheVertexSitsOverTheBowl() {
        #expect(ChkGlyph.markLongRise / ChkGlyph.markShortRise <= 1.7)
        #expect(ChkGlyph.markLongRise > ChkGlyph.markShortRise)  // still a check, not a symmetric wedge
        let c = ChkGlyph.c.boundingBoxOfPath
        let v = ChkGlyph.markVertex.x + ChkGlyph.shiftX
        #expect(abs(v - c.midX) <= 0.5, "vertex \(v) vs bowl centre \(c.midX)")
    }

    @Test func theWholeGlyphIsCentredInTheGrid() {
        let b = ChkGlyph.c.boundingBoxOfPath.union(ChkGlyph.mark.boundingBoxOfPath)
        #expect(abs(b.midX - 9) <= 0.3 && abs(b.midY - 9) <= 0.3, "\(b)")
    }
}

@Suite struct ImageTests {
    @Test func menuBarImagesAreTemplatesOfTheRightSize() {
        for s in ChkIcon.State.allCases {
            let i = ChkIcon.menuBarImage(s)
            #expect(i.isTemplate && i.size == NSSize(width: 18, height: 18), "\(s)")
        }
        #expect(!ChkIcon.largeImage(side: 64).isTemplate)
    }

    @Test func idleHasInkOverTheLetterAndTheMarkAndNothingAtTheCorners() {
        let r = Raster.rep(.idle, px: 72)
        #expect(Raster.alpha(r, x: 9, y: 17.0 - 0.7) > 200 || Raster.alpha(r, x: 9, y: 16.6) > 200)  // c's bottom
        let tip = ChkGlyph.markVertex
        #expect(Raster.alpha(r, x: tip.x + ChkGlyph.shiftX, y: tip.y) > 200)  // the vertex of the mark
        for (x, y) in [(0.3, 0.3), (17.7, 0.3), (0.3, 17.7), (17.7, 17.7)] { #expect(Raster.alpha(r, x: x, y: y) == 0) }
    }

    @Test func workingLiftsAndFadesTheMarkAndKeepsTheLetter() {
        let idle = Raster.rep(.idle, px: 72), working = Raster.rep(.working, px: 72)
        #expect(Raster.alphas(idle) != Raster.alphas(working))
        let v = ChkGlyph.markVertex
        #expect(Raster.alpha(idle, x: v.x + ChkGlyph.shiftX, y: v.y) > 200)
        let bottom = v.y + ChkGlyph.markStroke / 2 - 0.05  // inside the idle mark's lower edge, below the lifted one
        let idle2 = Raster.rep(.idle, px: 144), working2 = Raster.rep(.working, px: 144)
        #expect(Raster.alpha(idle2, x: v.x + ChkGlyph.shiftX, y: bottom) > 200)
        #expect(Raster.alpha(working2, x: v.x + ChkGlyph.shiftX, y: bottom) == 0)  // the mark has moved up
        let lifted = Raster.alpha(working, x: v.x + ChkGlyph.shiftX, y: v.y)
        #expect(lifted > 100 && lifted < 130, "lifted mark alpha \(lifted)")  // ≈ 0.45 × 255
        let cInk = (x: 6.0, y: 12.3)  // inside the left stroke of the c
        #expect(Raster.alpha(working, x: cInk.x, y: cInk.y) == Raster.alpha(idle, x: cInk.x, y: cInk.y))
        #expect(Raster.alpha(idle, x: cInk.x, y: cInk.y) > 250)
    }

    @Test func noInkInTheTopRowOfAnyState() {
        for s in ChkIcon.State.allCases {
            let r = Raster.rep(s, px: 72)  // 4 px per pt: row 0 is the top 0.25 pt
            let top = (0..<72).map { Int(r.bitmapData![$0 * 4 + 3]) }
            #expect(top.allSatisfy { $0 == 0 }, "\(s) has ink in the top 0.25 pt")
        }
    }

    @Test func noAccessibilityCutsAGapOnBothSidesOfTheSlash() {
        let idle = Raster.rep(.idle, px: 144), slashed = Raster.rep(.noAccessibility, px: 144)
        #expect(Raster.alphas(idle) != Raster.alphas(slashed))
        let a = ChkGlyph.slashFrom, b = ChkGlyph.slashTo
        let len = hypot(b.x - a.x, b.y - a.y)
        let nx = -(b.y - a.y) / len, ny = (b.x - a.x) / len  // unit normal
        let off = ChkGlyph.slashStroke / 2 + 0.5  // inside the knock-out band, outside the slash
        var checked = 0
        for i in 0...200 {
            let t = CGFloat(i) / 200
            let x = a.x + (b.x - a.x) * t, y = a.y + (b.y - a.y) * t
            let sides = [(x + nx * off, y + ny * off), (x - nx * off, y - ny * off)]
            guard sides.allSatisfy({ Raster.alpha(idle, x: $0.0, y: $0.1) > 250 }) else { continue }  // ink in the idle glyph
            #expect(Raster.alpha(slashed, x: x, y: y) > 250, "slash ink at t=\(t)")
            for s in sides { #expect(Raster.alpha(slashed, x: s.0, y: s.1) == 0, "gap at t=\(t)") }
            checked += 1
        }
        #expect(checked > 5, "no place where the slash crosses ink")
    }

    @Test func theIconsetHasAllTenSizes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chk-iconset-\(UUID().uuidString).iconset")
        defer { try? FileManager.default.removeItem(at: dir) }
        try ChkIcon.writeIconset(to: dir)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(names.count == 10 && names.contains("icon_512x512@2x.png") && names.contains("icon_16x16.png"))
        let rep = try #require(NSBitmapImageRep(data: Data(contentsOf: dir.appendingPathComponent("icon_512x512@2x.png"))))
        #expect(rep.pixelsWide == 1024)
        #expect(Raster.alpha(rep, x: 0.1, y: 0.1) == 0)  // outside the squircle: transparent
        #expect(Raster.alpha(rep, x: 9, y: 9) == 255)
    }
}
