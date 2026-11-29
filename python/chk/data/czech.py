"""Czech letter facts: diacritic stripping, word tokenisation, variant sets."""

import re
import unicodedata

_PAIRS = (
    "á a é e ě e í i ó o ú u ů u ý y č c ď d ň n ř r š s ť t ž z "
    "Á A É E Ě E Í I Ó O Ú U Ů U Ý Y Č C Ď D Ň N Ř R Š S Ť T Ž Z"
).split()
STRIP_MAP = {_PAIRS[i]: _PAIRS[i + 1] for i in range(0, len(_PAIRS), 2)}
_STRIP_TABLE = str.maketrans(STRIP_MAP)

# base letter -> the letters it may stand for (lower case; §2.4 of the plan)
VARIANTS = {
    "a": "aá", "c": "cč", "d": "dď", "e": "eéě", "i": "ií", "n": "nň", "o": "oó",
    "r": "rř", "s": "sš", "t": "tť", "u": "uúů", "y": "yý", "z": "zž",
}  # fmt: skip
CZECH_DIACRITIC_LETTERS = frozenset(STRIP_MAP)
# letters that can carry a diacritic: a word containing one is an "alpha word" (stricter metric)
AMBIGUOUS_BASE = frozenset(VARIANTS) | frozenset(k.upper() for k in VARIANTS)

# a word = a run of letters (digits and underscores are not words)
LETTER_RE = re.compile(r"[^\W\d_]")
WORD_RE = re.compile(r"[^\W\d_]+")
CZECH_LETTERS = frozenset("abcdefghijklmnopqrstuvwxyz") | {c.lower() for c in CZECH_DIACRITIC_LETTERS}


def letter_stats(s: str) -> tuple[int, int, int]:
    """(letters, Czech-alphabet letters, letters carrying a Czech mark) of `s`; shared by the
    "mostly Czech" filters of the eval sentences and of the training paragraphs."""
    letters = LETTER_RE.findall(s)
    return (
        len(letters),
        sum(c.lower() in CZECH_LETTERS for c in letters),
        sum(c in CZECH_DIACRITIC_LETTERS for c in letters),
    )


_TOKEN_RE = re.compile(r"\w+|[^\w\s]")


def strip_diacritics(text: str) -> str:
    """Remove háčky, čárky and kroužek from Czech letters only; everything else is untouched."""
    return unicodedata.normalize("NFC", text).translate(_STRIP_TABLE)


def words(text: str) -> list[str]:
    return WORD_RE.findall(text)


def has_ambiguous_letter(stripped_word: str) -> bool:
    return any(c in AMBIGUOUS_BASE for c in stripped_word)


def match_case(template: str, word: str) -> str:
    """Give `word` the capitalisation pattern of `template` (all-caps, Title, or lower)."""
    if len(template) > 1 and template.isupper():
        return word.upper()
    if template[:1].isupper():
        return word[:1].upper() + word[1:]
    return word


def tokenize(text: str) -> list[str]:
    """Regex tokenisation used to map model output onto M2 token positions (matches the UDPipe
    tokenisation of GECCC sources on ~96 % of sentences, see `tok_ok` in chk.data.gecsets)."""
    return _TOKEN_RE.findall(text)
