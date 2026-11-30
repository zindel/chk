"""The ⌃⌥G reference pipeline (plan §6): the eval reference of the Swift `Pipeline.grammar`.

    NFC → keep surrounding whitespace → stage A on the core text → protected spans restored →
    chunks → stage B per chunk → guardrails per chunk → reassemble.

Offsets are Unicode scalars of the NFC text. Stage A keeps the scalar count (it replaces one letter by
its accented variant), which is what lets the protected spans of the input be copied back by offset; a
stage A output of another length is a bug and makes the whole pipeline return the NFC input.
"""

import unicodedata
from collections.abc import Callable
from dataclasses import dataclass, field

from chk.data.czech import strip_diacritics
from chk.eval.protected import protected_spans
from chk.gec import edits, guardrails
from chk.gec.chunker import chunk_spans
from chk.gec.edits import EditPolicy
from chk.gec.guardrails import CONSERVATIVE, Rejection, Thresholds
from chk.gec.textutil import trim, trim_span

# Spans of these classes are put back after stage A exactly. An ALL-CAPS word may change only by diacritic variants
# (`PRILIS` → `PŘÍLIŠ`); any other change is put back. Stage B may not change them at all (the guardrails).
RESTORE_AFTER_STAGE_A = {
    "url",
    "email",
    "code",
    "mention",
    "channel",
    "phone",
    "datetime",
    "number_unit",
    "emoji",
    "digits",
}
FALLBACK_SHARE = 0.5
THINK_EMPTY = "<think>\n\n</think>"


@dataclass
class Generated:
    """What stage B returns for one chunk."""

    text: str
    truncated: bool = False
    prompt_tokens: int = 0
    gen_tokens: int = 0
    seconds: float = 0.0
    decode_tps: float = 0.0


StageA = Callable[[str], str]
StageB = Callable[[str], Generated]


def clean_raw(raw: str) -> str:
    """The shipped output cleaning: an empty think block and the surrounding whitespace go; nothing else."""
    s = trim(raw)
    while s.startswith(THINK_EMPTY):
        s = trim(s[len(THINK_EMPTY) :])
    return unicodedata.normalize("NFC", s)


def split_whitespace(text: str) -> tuple[str, str, str]:
    a, b = trim_span(text, 0, len(text))
    return text[:a], text[a:b], text[b:]


def protect_stage_a(core: str, restored: str) -> str:
    """Copy the protected spans of `core` over `restored`; equal length is required."""
    if len(restored) != len(core):
        raise ValueError(f"stage A changed the length: {len(core)} -> {len(restored)}")
    out = list(restored)
    for a, b, kind in protected_spans(core):
        if kind in RESTORE_AFTER_STAGE_A or (
            kind == "allcaps" and strip_diacritics("".join(out[a:b])) != strip_diacritics(core[a:b])
        ):
            out[a:b] = core[a:b]
    return "".join(out)


def diacritics_only(text: str, stage_a: StageA) -> str:
    """⌃⌥D: the same normalisation and protection, no stage B."""
    return prepare(text, stage_a).stage_a_output


@dataclass
class Chunk:
    index: int
    start: int
    end: int
    source: str  # the stage A text of the span
    generated: Generated | None = None


@dataclass
class Decision:
    """What the guardrails made of one chunk's answer."""

    index: int
    answer: str  # the model's cleaned answer
    text: str  # what goes into the result when accepted: the answer, or its conservative edits only
    rejection: Rejection | None = None
    edits_kept: int = 0
    edits_dropped: int = 0


@dataclass
class Prepared:
    input: str
    nfc: str
    lead: str
    trail: str
    stage_a: str  # core after stage A and protection (no whitespace around)
    chunks: list[Chunk] = field(default_factory=list)
    error: str | None = None

    @property
    def stage_a_output(self) -> str:
        """The whole text after stage A: what ⌃⌥D returns, and what a rejected chunk keeps."""
        return self.lead + self.stage_a + self.trail

    def assemble(self, replacements: dict[int, str]) -> str:
        out, pos = [], 0
        for c in self.chunks:
            out += [self.stage_a[pos : c.start], replacements.get(c.index, c.source)]
            pos = c.end
        out.append(self.stage_a[pos:])
        return self.lead + "".join(out) + self.trail


def prepare(text: str, stage_a: StageA) -> Prepared:
    nfc = unicodedata.normalize("NFC", text)
    lead, core, trail = split_whitespace(nfc)
    if not core:
        return Prepared(text, nfc, lead, trail, "")
    try:
        a = protect_stage_a(core, stage_a(core))
    except ValueError as e:
        return Prepared(text, nfc, lead, trail, core, error=str(e))
    p = Prepared(text, nfc, lead, trail, a)
    p.chunks = [Chunk(i, s, e, a[s:e]) for i, (s, e) in enumerate(chunk_spans(a))]
    return p


@dataclass
class Result:
    prepared: Prepared
    output: str  # guarded
    raw_output: str  # every chunk replaced by the model's answer, no guardrails
    fallback: str  # none | diacritics_only
    decisions: list[Decision] = field(default_factory=list)

    @property
    def stage_a_output(self) -> str:
        return self.prepared.stage_a_output

    @property
    def rejected(self) -> list[Decision]:
        return [d for d in self.decisions if d.rejection]


def finish(p: Prepared, th: Thresholds = CONSERVATIVE, policy: EditPolicy | None = None) -> Result:
    """Runs the guardrails over the generated chunks and assembles the guarded and the raw text. With a `policy` the
    answer is first cut down to its conservative edits (`edits.filter_edits`); the checks on the model's raw answer
    (truncated, empty, leak, newlines) still reject the whole chunk, the others judge the text that results."""
    raw, good, decisions = {}, {}, []
    for c in p.chunks:
        g = c.generated
        if g is None:
            continue
        answer = clean_raw(g.text)
        d = Decision(c.index, answer, answer)
        if policy is None:
            d.rejection = guardrails.check(c.source, answer, g.truncated, th)
        else:
            d.rejection = guardrails.check(c.source, answer, g.truncated, th, guardrails.ANSWER_CHECKS)
            if d.rejection is None:
                r = edits.filter_edits(c.source, answer, policy)
                d.text, d.edits_kept, d.edits_dropped = r.text, r.kept, r.dropped
                d.rejection = guardrails.check(c.source, d.text, False, th, guardrails.TEXT_CHECKS)
        decisions.append(d)
        raw[c.index] = answer
        if d.rejection is None:
            good[c.index] = d.text
    n = len(p.chunks)
    fallback = "none"
    if n and sum(d.rejection is not None for d in decisions) / n >= FALLBACK_SHARE:
        fallback, good = "diacritics_only", {}
    out = p.assemble(good) if p.chunks else p.stage_a_output
    return Result(p, out, p.assemble(raw), fallback, decisions)


def run(
    text: str,
    stage_a: StageA,
    stage_b: StageB,
    th: Thresholds = CONSERVATIVE,
    policy: EditPolicy | None = None,
) -> Result:
    p = prepare(text, stage_a)
    for c in p.chunks:
        c.generated = stage_b(c.source)
    return finish(p, th, policy)
