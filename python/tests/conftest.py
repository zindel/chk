import pytest

from chk.data import gecsets
from chk.paths import EVAL

needs_geccc = pytest.mark.skipif(not gecsets.GECCC_ZIP.exists(), reason="GECCC not fetched (make fetch)")
needs_wiki_sets = pytest.mark.skipif(
    not (EVAL / "diac-wiki-test.jsonl").exists(), reason="Wikipedia sets not built (make data)"
)
