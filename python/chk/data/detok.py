"""Small rule-based Czech detokeniser for tokenised M2 text (AKCES-GEC ships tokenised only).
Checked against GECCC's own detokenised inputs in tests/test_data.py."""

_NO_SPACE_BEFORE = set(".,;:!?)]}%…”’")
_NO_SPACE_AFTER = set("([{„‚")


def detokenize(tokens: list[str]) -> str:
    out: list[str] = []
    quote_open = False  # state for symmetric ASCII quotes
    czech_open = False  # inside „ ... “
    glue_next = False
    for tok in tokens:
        if tok == "“" and czech_open:  # closing quote of a „ ... “ pair
            out.append(tok)
            czech_open, glue_next = False, False
            continue
        if tok == "„":
            czech_open = True
        if tok == '"':
            if not quote_open:
                if out:
                    out.append(" ")
                out.append(tok)
                glue_next = True
            else:
                out.append(tok)
                glue_next = False
            quote_open = not quote_open
            continue
        attach = tok[0] in _NO_SPACE_BEFORE and (len(tok) == 1 or not tok[1:].isalnum())
        if out and not glue_next and not attach:
            out.append(" ")
        out.append(tok)
        glue_next = tok in _NO_SPACE_AFTER or (tok[-1] in _NO_SPACE_AFTER and len(tok) == 1)
    return "".join(out)
