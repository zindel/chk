import CoreGraphics

/// The chk glyph: a "c" with a check-shaped háček. Design grid 18 × 18 pt, y down. Everything is constant data, so the
/// shape never depends on a system font or on CoreText at runtime.
public enum ChkGlyph {
    public static let grid: CGFloat = 18

    /// The letter "c" (SF Pro Heavy, outline frozen from the designer's generator). Path syntax: M L Q Z, absolute.
    static let cData = "M9.561 17.426Q7.956 17.426 6.853 16.84Q5.75 16.253 5.182 15.109Q4.615 13.966 4.615 12.306L4.615 12.289Q4.615 10.636 5.181 9.503Q5.748 8.37 6.851 7.785Q7.954 7.199 9.558 7.199Q10.912 7.199 11.886 7.659Q12.861 8.119 13.416 8.979Q13.972 9.84 14.068 11.044L14.058 11.059L11.215 11.059L11.207 11.043Q11.106 10.341 10.7 9.952Q10.295 9.563 9.58 9.563Q8.98 9.563 8.582 9.866Q8.184 10.169 7.983 10.773Q7.783 11.376 7.783 12.29L7.783 12.307Q7.783 13.224 7.984 13.839Q8.185 14.453 8.583 14.758Q8.981 15.062 9.58 15.062Q10.281 15.062 10.683 14.71Q11.084 14.359 11.198 13.656L11.216 13.64L14.056 13.632L14.058 13.669Q13.956 14.823 13.394 15.667Q12.831 16.51 11.863 16.968Q10.895 17.426 9.561 17.426Z"

    /// Horizontal shift that centres the whole glyph (c and mark) in the grid.
    static let shiftX: CGFloat = -0.34

    /// The mark: a stroked chevron whose vertex sits over the bowl of the c. The long arm is 1.67 × the short one.
    static let markStroke: CGFloat = 2.1
    static let markVertex = CGPoint(x: 9.0, y: 4.84)
    static let markShortRise: CGFloat = 2.1  // each arm rises 1:1 from the vertex (45°)
    static let markLongRise: CGFloat = 3.5

    // SF Symbols `.slash`: top-left to bottom-right, round caps, 0.9 pt of clear gap on both sides. Inset by 1 pt from the
    // glyph's bounds the line would be too steep (x 5.3 ... 12.7) and cut the c's left side into a stray crescent, so it
    // spans the bounds in x (4.3 ... 13.7) and is inset 3 pt in y, at about 52° from horizontal.
    static let slashStroke: CGFloat = 1.5
    static let slashKnockout: CGFloat = 3.3  // slash stroke + 0.9 pt of clear gap on each side
    static let slashFrom = CGPoint(x: 4.3, y: 3.0)
    static let slashTo = CGPoint(x: 13.7, y: 15.0)

    private static func shifted(_ p: CGPath) -> CGPath {
        var t = CGAffineTransform(translationX: shiftX, y: 0)
        return p.copy(using: &t) ?? p
    }

    /// The letter, filled (nonzero).
    public static let c: CGPath = shifted(parse(cData))

    /// Centre line of the mark.
    private static let markLine: CGPath = {
        let v = markVertex
        let m = CGMutablePath()
        m.move(to: CGPoint(x: v.x - markShortRise, y: v.y - markShortRise))
        m.addLine(to: v)
        m.addLine(to: CGPoint(x: v.x + markLongRise, y: v.y - markLongRise))
        return shifted(m)
    }()

    /// The mark as a filled outline (butt caps, round join).
    public static let mark: CGPath = markLine.copy(strokingWithWidth: markStroke, lineCap: .butt, lineJoin: .round, miterLimit: 10)

    private static let slashLine: CGPath = {
        let m = CGMutablePath()
        m.move(to: slashFrom)
        m.addLine(to: slashTo)
        return m
    }()
    public static let slash: CGPath = slashLine.copy(strokingWithWidth: slashStroke, lineCap: .round, lineJoin: .round, miterLimit: 10)
    public static let slashClear: CGPath = slashLine.copy(strokingWithWidth: slashKnockout, lineCap: .round, lineJoin: .round, miterLimit: 10)

    static func parse(_ d: String) -> CGPath {
        let m = CGMutablePath()
        var nums: [CGFloat] = []
        var cmd: Character = "M"
        func flush() {
            switch cmd {
            case "M": if nums.count >= 2 { m.move(to: CGPoint(x: nums[0], y: nums[1])) }
            case "L": if nums.count >= 2 { m.addLine(to: CGPoint(x: nums[0], y: nums[1])) }
            case "Q": if nums.count >= 4 { m.addQuadCurve(to: CGPoint(x: nums[2], y: nums[3]), control: CGPoint(x: nums[0], y: nums[1])) }
            case "Z": m.closeSubpath()
            default: break
            }
            nums = []
        }
        var token = ""
        func endNumber() { if !token.isEmpty { nums.append(CGFloat(Double(token) ?? 0)); token = "" } }
        for ch in d {
            if "MLQZ".contains(ch) { endNumber(); flush(); cmd = ch }
            else if ch == " " { endNumber() }
            else { token.append(ch) }
        }
        endNumber(); flush()
        return m
    }
}
