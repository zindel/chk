import pytest

from chk.eval import text
from chk.eval.protected import protected_tokens, survives


def toks(s):
    return s.split()


def test_gleu_perfect_and_uncorrected():
    src, ref = toks("a b c d"), toks("a b x d")
    assert text.gleu([src], [ref], [[ref]]) == pytest.approx(1.0)
    # uncorrected output: hand count — unigrams 2 matches (3 minus the source-only 'c'),
    # bigrams 1 match minus 2 source-only bigrams → 0, so GLEU is 0
    assert text.gleu([src], [src], [[ref]]) == 0.0


def test_gleu_prefers_the_closer_correction():
    src, ref = toks("a b c d e f"), toks("a b x d e f")
    good = toks("a b x d e f")
    bad = toks("a q c d e f")
    assert text.gleu([src], [good], [[ref]]) > text.gleu([src], [bad], [[ref]])


def test_chrf_identity_and_difference():
    assert text.chrf(["Ahoj světe"], [["Ahoj světe"]]) == pytest.approx(100.0)
    wrong = text.chrf(["Ahoj svete"], [["Ahoj světe"]])
    assert 0 < wrong < 100
    # with two references the better one counts
    assert text.chrf(["Ahoj světe"], [["Ahoj svete", "Ahoj světe"]]) == pytest.approx(100.0)


def test_noop_accuracy():
    assert text.noop_accuracy(["a", "b"], ["a", "c"]) == 0.5
    assert text.noop_accuracy(["a"], ["a "]) == 0.0  # exact match, whitespace counts


def test_protected_survival_counts_dropped_tokens():
    inp = ["Napiš na a@b.cz nebo https://x.cz/a"]
    assert text.protected_survival(inp, inp)["token_survival"] == 1.0
    out = ["Napiš na a@b.cz nebo https://x.cz/b"]
    r = text.protected_survival(inp, out)
    assert r["token_survival"] == 0.5 and r["item_survival"] == 0.0
    assert r["n_protected_tokens"] == 2


def test_protected_multiplicity():
    inp = ["2 kg a 2 kg"]
    assert text.protected_survival(inp, ["2 kg"])["token_survival"] == 0.5


def test_length_ratio_hand_values():
    r = text.length_ratio(["abcd", "abcd"], ["ab", "abcdef"])
    assert r["chars"]["mean"] == 1.0 and r["chars"]["min"] == 0.5 and r["chars"]["max"] == 1.5
    r = text.length_ratio(["a b c d"], ["a b"])
    assert r["words"]["mean"] == 0.5


@pytest.mark.parametrize(
    "txt,expected",
    [
        ("viz https://a.cz/x?y=1.", ["https://a.cz/x?y=1"]),
        ("(https://a.cz/p_(x))", ["https://a.cz/p_(x)"]),
        ("mail jan.novak@firma.cz, díky", ["jan.novak@firma.cz"]),
        ("ahoj @petr a #general", ["@petr", "#general"]),
        ("spusť `git status` teď", ["`git status`"]),
        ("rychlost 130 km/h a 6,5 l", ["130 km/h", "6,5 l"]),
        ("dne 3. 5. 2024 v 10:30", ["3. 5. 2024", "10:30"]),
        ("NASA a ČEZ ale ne ok", ["NASA", "ČEZ"]),
        ("super 😀👍 ok", ["😀👍"]),
        ("objednávka abc123x.", ["abc123x"]),
        ("+420 777 123 456", ["+420 777 123 456"]),
        ("obyčejná věta bez ničeho.", []),
    ],
)
def test_protected_token_extraction(txt, expected):
    assert protected_tokens(txt) == expected


def test_survives_for_hand_listed_tokens():
    assert survives(["a@b.cz", "10:30"], "napsal a@b.cz v 10:30")
    assert not survives(["a@b.cz", "10:30"], "napsal a@b.cz v 10.30")
    assert not survives(["x", "x"], "x")  # multiplicity
