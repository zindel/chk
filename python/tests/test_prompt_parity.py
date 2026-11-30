import json

import pytest

from chk.gec import prompts
from chk.gec.promptparity import FIXTURE, MODEL_DIRS, build
from chk.paths import MODELS


def test_fixture_messages_are_the_python_prompt():
    fx = json.loads(FIXTURE.read_text(encoding="utf8"))
    assert fx["prompt_version"] == prompts.PROMPT_VERSION
    assert fx["messages"] == [prompts.gec_messages(t, few_shot=True) for t in fx["inputs"]]
    assert len(fx["inputs"]) >= 8
    # the fixture can fail: it contains diacritics, a newline, an emoji and quotes
    joined = "".join(fx["inputs"])
    assert "ě" in joined and "\n" in "".join(fx["inputs"]) and "😀" in joined and "„" in joined


@pytest.mark.skipif(
    not all((MODELS / m / "tokenizer.json").exists() for m in MODEL_DIRS),
    reason="model tokenizers not fetched",
)
def test_regenerating_gives_the_committed_fixture():
    assert build() == json.loads(FIXTURE.read_text(encoding="utf8")), (
        "prompts.py or a tokenizer changed: run `python -m chk.gec.promptparity` and review the diff"
    )
