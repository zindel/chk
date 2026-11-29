"""M2 format (Dahlmeier & Ng 2012) reader.

    S <tokenised source>
    A <start> <end>|||<type>|||<correction>|||REQUIRED|||-NONE-|||<annotator id>

`noop` edits (`A -1 -1|||noop|||...`) mean "annotator saw no error"; they create the annotator but
no edit. Sentences are delimited by `S` lines (AKCES-GEC uses extra blank lines for paragraph and
document boundaries; those are ignored here).
"""

from dataclasses import dataclass, field


@dataclass(frozen=True)
class Edit:
    start: int  # token index, inclusive
    end: int  # exclusive; start == end is an insertion
    type: str
    correction: str  # "" = deletion


@dataclass
class M2Sentence:
    tokens: list[str]
    edits: dict[int, list[Edit]] = field(default_factory=dict)  # annotator id -> edits (may be [])


def parse_m2(text: str) -> list[M2Sentence]:
    out: list[M2Sentence] = []
    for line in text.split("\n"):
        line = line.rstrip("\r")
        if line.startswith("S "):
            out.append(M2Sentence(tokens=line[2:].split()))
        elif line.startswith("A "):
            fields = line[2:].split("|||")
            span, etype, corr, annotator = fields[0], fields[1], fields[2], int(fields[-1])
            edits = out[-1].edits.setdefault(annotator, [])
            if etype == "noop" or span.startswith("-1"):
                continue
            s, e = (int(x) for x in span.split())
            edits.append(Edit(s, e, etype, corr))
    return out


def apply_edits(tokens: list[str], edits: list[Edit]) -> list[str]:
    """Apply non-overlapping edits (sorted by position) to a token list."""
    out: list[str] = []
    pos = 0
    for e in sorted(edits, key=lambda e: (e.start, e.end)):
        if e.start < pos:
            continue  # overlapping edit: skip, keeps output deterministic
        out.extend(tokens[pos : e.start])
        out.extend(e.correction.split())
        pos = e.end
    out.extend(tokens[pos:])
    return out


def edits_to_json(edits: dict[int, list[Edit]]) -> dict[str, list[list]]:
    """annotator -> [[start, end, type, correction]], the form stored in the JSONL eval sets."""
    return {str(a): [[e.start, e.end, e.type, e.correction] for e in es] for a, es in edits.items()}


def edits_from_json(edits: dict[str, list[list]]) -> dict[int, list[Edit]]:
    return {int(a): [Edit(s, e, t, c) for s, e, t, c in es] for a, es in edits.items()}
