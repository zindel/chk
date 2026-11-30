"""`logprob_pairs` keeps its memory bounded by the answer (the first version kept [prompt + answer, vocab] float32
logits: a 12 GB process killed the Mac)."""

import pytest

mx = pytest.importorskip("mlx.core")
from mlx.utils import tree_flatten  # noqa: E402
from mlx_lm.models import qwen3  # noqa: E402

from chk.gec.confidence import logprob_pairs  # noqa: E402

VOCAB, PROMPT, ANSWER = 152_000, 400, 30


def tiny_model():
    mx.random.seed(0)
    args = qwen3.ModelArgs(
        model_type="qwen3", hidden_size=64, num_hidden_layers=2, intermediate_size=128, num_attention_heads=4,
        rms_norm_eps=1e-6, vocab_size=VOCAB, num_key_value_heads=2, max_position_embeddings=2048, head_dim=16,
        tie_word_embeddings=True, rope_theta=10000.0,
    )  # fmt: skip
    model = qwen3.Model(args)
    mx.eval(model.parameters())
    return model


def weights_bytes(model) -> int:
    return sum(v.nbytes for _, v in tree_flatten(model.parameters()))


def case():
    prompt = [(i * 7919) % VOCAB for i in range(PROMPT)]
    out = [(i * 104729) % VOCAB for i in range(ANSWER)]
    queries = [
        (0, out[0], 5),
        (7, out[7], 123),
        (ANSWER, 42, 7),
    ]  # (position, wrote, copied); the last one is the EOS slot
    return prompt, out, queries


def naive(model, prompt, out, queries):
    """The old formulation: all logits of prompt + answer as float32 [L, V]."""
    logits = model(mx.array([[*prompt, *out]]))[0].astype(mx.float32)
    lse = mx.logsumexp(logits, axis=-1)
    res = []
    for k, chosen, copy in queries:
        row = len(prompt) - 1 + k
        res.append(float(logits[row, chosen] - lse[row]) - float(logits[row, copy] - lse[row]))
    mx.eval(res)
    return res


def peak_of(fn) -> int:
    mx.clear_cache()
    mx.reset_peak_memory()
    fn()
    return mx.get_peak_memory()


def test_margins_equal_the_full_logits_computation():
    model = tiny_model()
    prompt, out, queries = case()
    got = logprob_pairs(model, prompt, out, queries)
    assert got == pytest.approx(naive(model, prompt, out, queries), abs=2e-3)
    assert len(set(round(g, 3) for g in got)) == 3  # the three queries are not accidentally equal


def test_peak_memory_of_one_item_is_bounded_by_the_answer_not_the_prompt():
    model = tiny_model()
    prompt, out, queries = case()
    base = weights_bytes(model)
    bound = base + 4 * (ANSWER + 1) * VOCAB * 4 + (16 << 20)  # a few float32 [answer, vocab] copies and slack
    new = peak_of(lambda: logprob_pairs(model, prompt, out, queries))
    old = peak_of(lambda: naive(model, prompt, out, queries))
    print(
        f"weights {base / 2**20:.0f} MiB, bound {bound / 2**20:.0f} MiB, new peak {new / 2**20:.0f} MiB, old peak {old / 2**20:.0f} MiB"
    )
    assert new < bound
    assert old > bound  # the old formulation would fail this test
