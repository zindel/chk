import Foundation

/// The grammar prompt (docs/PLAN.md §5.2), mirrored byte for byte from `python/chk/gec/prompts.py`; the parity
/// test compares `messages(for:)` with `Fixtures/prompt-parity.json`, which is generated from the Python side.
/// Change it only together with `version` (and the Python `PROMPT_VERSION`).
public enum GrammarPrompt {
    public static let version = "gec-v1"

    public static let system =
        "Jsi korektor češtiny. Oprav pouze jasné chyby (pravopis, diakritiku, interpunkci, shodu, pády). "
        + "Neměň styl ani význam. Vrať pouze opravený text."
    public static let mode = "konzervativní"

    /// Three fixed, hand-written pairs: i/y + commas + diacritics, a case ending, an already correct sentence.
    public static let fewShot: [(String, String)] = [
        (
            "Včera jsme sli do divadla a videli jsme hezkou hru, která se mi libila.",
            "Včera jsme šli do divadla a viděli jsme hezkou hru, která se mi líbila."
        ),
        (
            "Zeptal jsem se kamaráda jestli půjde s námi, ale on nechtěl.",
            "Zeptal jsem se kamaráda, jestli půjde s námi, ale on nechtěl."
        ),
        ("Zítra ráno pojedu vlakem do Brna.", "Zítra ráno pojedu vlakem do Brna."),
    ]

    public struct Message: Equatable, Sendable {
        public var role: String
        public var content: String
        public init(role: String, content: String) {
            self.role = role
            self.content = content
        }
    }

    public static func userMessage(_ chunk: String) -> String { "Režim: \(mode)\nText:\n\(chunk)" }

    /// System message, the three examples as user/assistant turns, then the chunk.
    public static func messages(for chunk: String) -> [Message] {
        var out = [Message(role: "system", content: system)]
        for (src, tgt) in fewShot {
            out.append(Message(role: "user", content: userMessage(src)))
            out.append(Message(role: "assistant", content: tgt))
        }
        out.append(Message(role: "user", content: userMessage(chunk)))
        return out
    }

    /// `max_tokens = 1.5 × input tokens + 16` (docs/PLAN.md §5.2).
    public static func maxNewTokens(inputTokens: Int) -> Int { Int(1.5 * Double(inputTokens)) + 16 }
}
