/// Sliding windows over `n` positions: window `k` covers `[start, end)` and decides the
/// positions `[ownStart, ownEnd)`. Mirrors `chk.diacritics.restore.windows` (the first window
/// owns the head, the last one the tail, every other one its centre minus `margin` on each side).
public struct DiacriticsWindow: Equatable, Sendable {
    public let start: Int
    public let end: Int
    public let ownStart: Int
    public let ownEnd: Int
}

public func diacriticsWindows(count n: Int, window: Int = 512, stride: Int = 384, margin: Int = 64)
    -> [DiacriticsWindow]
{
    if n == 0 { return [] }
    var starts = [0]
    while starts[starts.count - 1] + window < n { starts.append(starts[starts.count - 1] + stride) }
    return starts.enumerated().map { k, s in
        let e = min(s + window, n)
        return DiacriticsWindow(
            start: s, end: e,
            ownStart: k == 0 ? 0 : s + margin,
            ownEnd: k == starts.count - 1 ? n : e - margin)
    }
}
