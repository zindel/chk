"""Fixed prompts (plan §5.2). The GEC prompt is mirrored byte-for-byte in Swift in Phase 3
(parity test); change it only together with PROMPT_VERSION."""

PROMPT_VERSION = "gec-v1"

SYSTEM = (
    "Jsi korektor češtiny. Oprav pouze jasné chyby (pravopis, diakritiku, interpunkci, "
    "shodu, pády). Neměň styl ani význam. Vrať pouze opravený text."
)
# System prompts by version, for the bake-off (`--prompt`). `gec-v1` is the shipped one; `gec-v2` is the tightened variant
# tried on dev data in Phase 3 (not shipped): it says what to do with correct text and forbids touching words and names.
SYSTEMS: dict[str, str] = {
    PROMPT_VERSION: SYSTEM,
    "gec-v2": (
        "Jsi korektor češtiny. Oprav pouze zřejmé chyby (pravopis, diakritiku, interpunkci, shodu, pády). "
        "Pokud je text správně, vrať ho přesně tak, jak je. Neměň slova, jména, styl ani význam a nic "
        "nepřidávej ani nevynechávej. Vrať pouze opravený text."
    ),
}
MODE_CONSERVATIVE = "konzervativní"

# Three fixed, hand-written few-shot pairs. They are not taken from GECCC / AKCES-GEC / Wikipedia
# eval data. They cover: i/y + commas + diacritics, a case ending, and an already-correct sentence.
FEW_SHOT = (
    ("Včera jsme sli do divadla a videli jsme hezkou hru, která se mi libila.",
     "Včera jsme šli do divadla a viděli jsme hezkou hru, která se mi líbila."),
    ("Zeptal jsem se kamaráda jestli půjde s námi, ale on nechtěl.",
     "Zeptal jsem se kamaráda, jestli půjde s námi, ale on nechtěl."),
    ("Zítra ráno pojedu vlakem do Brna.",
     "Zítra ráno pojedu vlakem do Brna."),
)  # fmt: skip


def user_message(chunk: str, mode: str = MODE_CONSERVATIVE) -> str:
    return f"Režim: {mode}\nText:\n{chunk}"


def gec_messages(chunk: str, few_shot: bool = False, system: str | None = None) -> list[dict]:
    msgs = [{"role": "system", "content": SYSTEM if system is None else system}]
    if few_shot:
        for src, tgt in FEW_SHOT:
            msgs += [
                {"role": "user", "content": user_message(src)},
                {"role": "assistant", "content": tgt},
            ]
    msgs.append({"role": "user", "content": user_message(chunk)})
    return msgs


# Baseline (c) for stage A: the LLM asked to restore diacritics only.
DIAC_SYSTEM = (
    "Jsi nástroj pro doplňování české diakritiky. Doplň správnou diakritiku (háčky, čárky, "
    "kroužek) do textu. Neměň slova, jejich pořadí ani interpunkci. Vrať pouze text s diakritikou."
)


def diacritics_messages(stripped: str) -> list[dict]:
    return [
        {"role": "system", "content": DIAC_SYSTEM},
        {"role": "user", "content": f"Text:\n{stripped}"},
    ]
