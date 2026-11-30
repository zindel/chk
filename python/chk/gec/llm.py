"""Thin mlx-lm wrapper: greedy decoding, thinking disabled, per-call timing."""

import time
from dataclasses import dataclass
from pathlib import Path

from chk import memguard
from chk.gec.guardrails import has_leak
from chk.gec.pipeline import Generated
from chk.gec.postprocess import clean_output
from chk.paths import QWEN3_1_7B_4BIT

# output budget = factor × input tokens + slack. SHIPPED is the app's rule (plan §5.2); the
# baselines use the larger BASELINE budget so that zero-shot models which echo the prompt before
# answering are not cut off in the middle of their answer.
SHIPPED_BUDGET = (1.5, 16)
BASELINE_BUDGET = (3.0, 32)
# `generate` frees the MLX buffer cache every this many calls (freeing it at every call would distort the tok/s of a
# speed measurement); `memguard.check()` at every call stops the job at once when the watchdog tripped.
CLEAR_CACHE_EVERY = 25


@dataclass
class RawOutput:
    text: str
    truncated: bool  # hit the max_tokens budget


@dataclass
class Cleaned:
    raw: str
    text: str  # raw with the echoed scaffold removed
    truncated: bool
    leak: bool  # the raw output echoed the prompt scaffold


class Llm:
    def __init__(self, path: Path = QWEN3_1_7B_4BIT):
        self.path = path
        from mlx_lm import load

        if not (path / "model.safetensors").exists():
            raise FileNotFoundError(f"model missing: {path} (run make fetch)")
        self.model, self.tokenizer = load(str(path))
        self.calls = 0

    def prompt_ids(self, messages: list[dict]) -> list[int]:
        return self.tokenizer.apply_chat_template(
            messages, add_generation_prompt=True, enable_thinking=False, tokenize=True
        )

    def count_tokens(self, text: str) -> int:
        return len(self.tokenizer.encode(text, add_special_tokens=False))

    def max_new_tokens(self, source: str, budget: tuple[float, int] = SHIPPED_BUDGET) -> int:
        factor, slack = budget
        return int(factor * self.count_tokens(source)) + slack

    def generate(self, messages: list[dict], max_tokens: int) -> Generated:
        """Greedy decoding (mlx-lm's default sampler is argmax), stops at EOS or max_tokens."""
        from mlx_lm import stream_generate

        self.calls += 1
        memguard.check()
        if self.calls % CLEAR_CACHE_EVERY == 0:
            memguard.checkpoint()
        ids = self.prompt_ids(messages)
        t0 = time.perf_counter()
        pieces: list[str] = []
        last = None
        for resp in stream_generate(self.model, self.tokenizer, prompt=ids, max_tokens=max_tokens):
            pieces.append(resp.text)
            last = resp
        dt = time.perf_counter() - t0
        text = "".join(pieces).strip()
        return Generated(
            text=text,
            gen_tokens=last.generation_tokens if last else 0,
            seconds=dt,
            decode_tps=last.generation_tps if last else 0.0,
            truncated=bool(last and last.finish_reason == "length"),
            prompt_tokens=len(ids),
        )

    def generate_batch(
        self, batch: list[list[dict]], max_tokens: list[int], batch_size: int = 8
    ) -> list[RawOutput]:
        """Greedy batched generation for quality numbers (speed numbers use `generate`).
        Prompts are processed in length order, `batch_size` at a time; results keep input order."""
        from mlx_lm import batch_generate

        ids = [self.prompt_ids(m) for m in batch]
        order = sorted(range(len(ids)), key=lambda i: len(ids[i]))
        out: list[RawOutput] = [RawOutput("", False)] * len(ids)
        for k in range(0, len(order), batch_size):
            memguard.checkpoint()
            idx = order[k : k + batch_size]
            resp = batch_generate(
                self.model, self.tokenizer, [ids[i] for i in idx],
                max_tokens=[max_tokens[i] for i in idx], return_token_ids=True,
            )  # fmt: skip
            for i, text, toks in zip(idx, resp.texts, resp.token_ids, strict=True):
                out[i] = RawOutput(text.strip(), len(toks) >= max_tokens[i])
        return out

    def correct_batch(
        self, batch: list[list[dict]], sources: list[str], budget: tuple[float, int] = BASELINE_BUDGET
    ) -> list[Cleaned]:
        """`generate_batch` with the per-source output budget, then `clean_output` / `has_leak`."""
        raw = self.generate_batch(batch, [self.max_new_tokens(s, budget) for s in sources])
        return [
            Cleaned(r.text, clean_output(r.text, s), r.truncated, has_leak(r.text))
            for r, s in zip(raw, sources, strict=True)
        ]
