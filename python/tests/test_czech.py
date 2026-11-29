from chk.data.czech import has_ambiguous_letter, match_case, strip_diacritics, tokenize, words
from chk.data.detok import detokenize
from chk.data.sentences import split_sentences


def test_strip_removes_every_czech_diacritic_and_keeps_everything_else():
    assert strip_diacritics("Příliš žluťoučký kůň úpěl ďábelské ódy") == (
        "Prilis zlutoucky kun upel dabelske ody"
    )
    assert strip_diacritics("ÁČĎÉĚÍŇÓŘŠŤÚŮÝŽ") == "ACDEEINORSTUUYZ"
    assert strip_diacritics("ö ñ ß 😀 123 .") == "ö ñ ß 😀 123 ."  # not Czech: untouched


def test_strip_normalises_decomposed_input():
    assert strip_diacritics("česky") == "cesky"  # c + combining caron → NFC č → c


def test_words_ignore_digits_and_punctuation():
    assert words("Je 5. května, ahoj_světe!") == ["Je", "května", "ahoj", "světe"]


def test_ambiguous_letter():
    assert has_ambiguous_letter("lese")
    assert not has_ambiguous_letter("v")  # v/k/m/l/p/b/f/g/h/j/q/w/x have no diacritic variant
    assert not has_ambiguous_letter("mlp")


def test_match_case():
    assert match_case("Ceska", "česká") == "Česká"
    assert match_case("CESKA", "česká") == "ČESKÁ"
    assert match_case("ceska", "česká") == "česká"
    assert match_case("A", "á") == "Á"  # single capital letter: Title, not shouting


def test_split_sentences_basic_and_abbreviations():
    text = "Přišel jsem domů. Byl tam např. Petr a tzv. kamarád. Co tam dělal? Nevím!"
    assert split_sentences(text) == [
        "Přišel jsem domů.",
        "Byl tam např. Petr a tzv. kamarád.",
        "Co tam dělal?",
        "Nevím!",
    ]


def test_split_sentences_initials_ordinals_and_paragraphs():
    assert split_sentences("Napsal to J. Novák. Potom odešel.") == [
        "Napsal to J. Novák.",
        "Potom odešel.",
    ]
    assert split_sentences("Je to 3. Máj. Ne.") == ["Je to 3. Máj.", "Ne."]
    assert split_sentences("První odstavec.\n\nDruhý odstavec bez tečky") == [
        "První odstavec.",
        "Druhý odstavec bez tečky",
    ]


def test_detokenize_matches_common_czech_typography():
    assert detokenize("Ahoj , světe !".split()) == "Ahoj, světe!"
    assert detokenize("Řekl : „ Ahoj “ .".split()) == "Řekl: „Ahoj“."
    assert detokenize("Je to ( jak se zdá ) fajn .".split()) == "Je to (jak se zdá) fajn."
    assert detokenize(["Řekl", '"', "ano", '"', "."]) == 'Řekl "ano".'


def test_tokenize_splits_punctuation_and_keeps_words_and_numbers_whole():
    assert tokenize("Ahoj, světe! Je to 3,5 kg.") == [
        "Ahoj", ",", "světe", "!", "Je", "to", "3", ",", "5", "kg", ".",
    ]  # fmt: skip
