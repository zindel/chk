"""Prompt parity fixture (`make prompt-parity`): the grammar prompt as the Python side renders it, for the
Swift tests to compare with `GrammarPrompt.messages` (byte for byte) and, with the real tokenizer, the chat
template output and the token ids.

`python -m chk.gec.promptparity` rewrites `app/Tests/ChkCoreTests/Fixtures/prompt-parity.json`;
`tests/test_prompt_parity.py` regenerates it in memory and compares, so a change to `prompts.py` or to a
model's template without a new fixture fails."""

import json
import sys
from pathlib import Path

from chk.gec import prompts
from chk.paths import GRAMMAR_MODEL_DIRS, MODELS, REPO

FIXTURE = REPO / "app" / "Tests" / "ChkCoreTests" / "Fixtures" / "prompt-parity.json"
MODEL_DIRS = tuple(d.name for d in GRAMMAR_MODEL_DIRS.values())
INPUTS = [
    "Ahoj světe.",
    "Dobrý den, píšu Vám ohledně včerejší schůzky, kde jsme se bavili o nové smlouvě.",
    "Zitra pojedeme na vylet do Brna, nezapomen si bundu.",
    "První odstavec končí tady.\nA tady začíná druhý.",
    "Řekl: „Přijdu v 15:30“ a poslal odkaz https://example.cz/a_b?c=1 s emailem jan@example.cz.",
    "Super nápad 😀👍🏽 díky, ahoj!",
    "To je \"citace\" a 'další' text s čísly 12,5 kg a 3.5.2026.",
    "Néco se stalo (NFD vstup) v č. 5, tzv. Dobré zprávy…",
]


def build() -> dict:
    from transformers import AutoTokenizer  # noqa: PLC0415

    out: dict = {"prompt_version": prompts.PROMPT_VERSION, "inputs": INPUTS,
                 "messages": [prompts.gec_messages(t, few_shot=True) for t in INPUTS], "models": {}}  # fmt: skip
    for name in MODEL_DIRS:
        path: Path = MODELS / name
        if not (path / "tokenizer.json").exists():
            continue
        tok = AutoTokenizer.from_pretrained(str(path))
        rendered, ids = [], []
        for msgs in out["messages"]:
            kw = {"add_generation_prompt": True, "enable_thinking": False}
            rendered.append(tok.apply_chat_template(msgs, tokenize=False, **kw))
            ids.append(tok.apply_chat_template(msgs, tokenize=True, **kw))
            if isinstance(ids[-1], dict) or hasattr(ids[-1], "input_ids"):
                ids[-1] = list(ids[-1]["input_ids"])
        out["models"][name] = {"rendered": rendered, "token_ids": ids,
                               "input_token_counts": [len(tok.encode(t, add_special_tokens=False)) for t in INPUTS]}  # fmt: skip
    return out


def main() -> None:
    data = build()
    if len(data["models"]) < len(MODEL_DIRS) and "--partial" not in sys.argv:
        raise SystemExit(
            f"missing tokenizer files for {set(MODEL_DIRS) - set(data['models'])}: run make fetch"
        )
    FIXTURE.write_text(json.dumps(data, ensure_ascii=False, indent=1) + "\n", encoding="utf8")
    print(f"wrote {FIXTURE}")


if __name__ == "__main__":
    main()
