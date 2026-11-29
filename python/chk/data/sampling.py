"""Deterministic subsampling shared by the eval-set builders and the runners."""

import hashlib


def pick(rows: list[dict], n: int, salt: str) -> list[dict]:
    """The n rows with the smallest sha256(salt|id), in that order (stable under row reordering)."""
    ordered = sorted(rows, key=lambda r: hashlib.sha256(f"{salt}|{r['id']}".encode()).hexdigest())
    return ordered[:n]
