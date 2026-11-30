"""Memory guard for every job that loads a model (MLX or PyTorch/MPS).

On 2026-11-29 a margins job at 11.9 GB resident next to an 8.6 GB VM on a 16 GB Mac ended in a kernel panic (watchdogd
timeout). Every model job therefore runs inside `guard(...)`:

    with memguard.guard("bakeoff"):
        for item in items:
            memguard.checkpoint()   # frees the MLX / MPS caches, raises MemoryAbort when the watchdog tripped
            ...

* the budget (`CHK_MEM_GB`, a per-job default, 6) becomes `mx.set_memory_limit`; the cache limit is a quarter of it
  (`mx.set_cache_limit`, at most 1 GB). For PyTorch it sets `PYTORCH_MPS_HIGH_WATERMARK_RATIO` (`configure_mps`,
  which must run before torch is imported: torch entry points import `chk.memguard` first and call it);
* a daemon thread samples the process RSS and the system's available memory (free + inactive + speculative pages of
  `vm_stat`) every two seconds. Over the budget, or below `CHK_MIN_FREE_GB` (default 1.5), it sets a flag; the next
  `checkpoint()` raises `MemoryAbort`, which `Guard.__exit__` turns into a message and exit status 75. Loops append
  and flush their per-item output, so a restart resumes. If the loop does not react within 8 s (`DEFAULT_GRACE_S`)
  the thread calls `os._exit(75)`;
* no dependency: `ps`, `vm_stat`.
"""

import os
import subprocess
import sys
import threading
from collections.abc import Callable

EXIT_CODE = 75  # EX_TEMPFAIL
GB = 1024**3
DEFAULT_BUDGET_GB = 6.0
DEFAULT_MIN_FREE_GB = 1.5
DEFAULT_GRACE_S = 8.0


class MemoryAbort(RuntimeError):
    """The watchdog tripped: the job must stop (cleanly) and can be restarted."""


def _env_float(name: str, default: float) -> float:
    try:
        return float(os.environ[name])
    except (KeyError, ValueError):
        return default


def budget_gb(default: float = DEFAULT_BUDGET_GB) -> float:
    return _env_float("CHK_MEM_GB", default)


def min_free_gb() -> float:
    return _env_float("CHK_MIN_FREE_GB", DEFAULT_MIN_FREE_GB)


def total_gb() -> float:
    return os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / GB


def rss_gb() -> float:
    """Resident set size of this process in GB (0.0 if `ps` fails)."""
    out = subprocess.run(["ps", "-o", "rss=", "-p", str(os.getpid())], capture_output=True, text=True).stdout
    try:
        return int(out.split()[0]) * 1024 / GB
    except (IndexError, ValueError):
        return 0.0


def parse_vm_stat(text: str) -> float:
    """Available memory in GB from `vm_stat` output: free + inactive + speculative pages."""
    page = 16384
    pages = 0
    for line in text.splitlines():
        if "page size of" in line:
            page = int(line.split("page size of")[1].split()[0])
        name, _, value = line.partition(":")
        if name.strip() in ("Pages free", "Pages inactive", "Pages speculative"):
            pages += int(value.strip().rstrip("."))
    return pages * page / GB


def available_gb() -> float:
    return parse_vm_stat(subprocess.run(["vm_stat"], capture_output=True, text=True).stdout)


def configure_mps(budget: float | None = None) -> None:
    """PyTorch MPS: cap the allocator at `budget` GB of this machine's memory. Must run before `import torch`."""
    budget = budget_gb() if budget is None else budget
    ratio = min(max(budget / total_gb(), 0.05), 1.0)
    os.environ.setdefault("PYTORCH_MPS_HIGH_WATERMARK_RATIO", f"{ratio:.3f}")
    os.environ.setdefault("PYTORCH_MPS_LOW_WATERMARK_RATIO", f"{ratio * 0.8:.3f}")


def configure_mlx(budget: float) -> None:
    import mlx.core as mx  # noqa: PLC0415

    mx.set_memory_limit(int(budget * GB))
    mx.set_cache_limit(int(min(1.0, budget / 4) * GB))


def free_caches() -> None:
    """Release the MLX buffer cache and, if torch is already loaded, the MPS cache."""
    mx = sys.modules.get("mlx.core")
    if mx is not None:
        mx.clear_cache()
    torch = sys.modules.get("torch")
    if torch is not None and torch.backends.mps.is_available():
        torch.mps.empty_cache()


class Guard:
    def __init__(
        self,
        job: str,
        budget: float,
        floor: float,
        rss_reader: Callable[[], float] = rss_gb,
        avail_reader: Callable[[], float] = available_gb,
        interval: float = 2.0,
        grace: float = DEFAULT_GRACE_S,
        hard_exit: Callable[[int], None] = os._exit,
    ):
        self.job, self.budget, self.floor = job, budget, floor
        self._rss, self._avail, self._hard_exit = rss_reader, avail_reader, hard_exit
        self.interval, self.grace = interval, grace
        self.reason: str | None = None
        self.tripped = threading.Event()
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._watch, name=f"memguard-{job}", daemon=True)

    def sample(self) -> str | None:
        """One watchdog sample: the reason to abort, or None."""
        rss, avail = self._rss(), self._avail()
        if rss > self.budget:
            return f"{self.job}: resident memory {rss:.1f} GB is over the budget of {self.budget:.1f} GB (CHK_MEM_GB)"
        if avail < self.floor:
            return (
                f"{self.job}: only {avail:.1f} GB of memory is available, "
                f"the floor is {self.floor:.1f} GB (CHK_MIN_FREE_GB)"
            )
        return None

    def trip(self, reason: str) -> None:
        if not self.tripped.is_set():
            self.reason = reason
            self.tripped.set()

    def _watch(self) -> None:
        while not self._stop.wait(self.interval):
            reason = self.sample()
            if reason:
                self.trip(reason)
                break
        if self.tripped.is_set() and not self._stop.wait(self.grace):  # the loop did not react
            print(
                f"memguard: {self.reason}; no reaction in {self.grace:.0f} s, exiting",
                file=sys.stderr,
                flush=True,
            )
            self._hard_exit(EXIT_CODE)

    def checkpoint(self) -> None:
        """Between items: free the caches, then stop if the watchdog tripped."""
        free_caches()
        if self.tripped.is_set():
            raise MemoryAbort(self.reason)

    def __enter__(self) -> "Guard":
        global _current
        _current = self
        self._thread.start()
        return self

    def __exit__(self, exc_type, exc, tb) -> bool:
        global _current
        _current = None
        self._stop.set()
        if exc_type is MemoryAbort:
            print(
                f"memguard: ABORT {exc}. Progress is saved; restart the job to resume.",
                file=sys.stderr,
                flush=True,
            )
            raise SystemExit(EXIT_CODE) from exc
        return False


_current: Guard | None = None


def guard(job: str, default_gb: float = DEFAULT_BUDGET_GB, mlx: bool = True) -> Guard:
    """The guard of a job. Applies the MLX limits now (`mlx=False` for torch-only jobs, which call `configure_mps`
    before importing torch) and refuses to start when the available memory is already under the floor. The watchdog
    runs inside `with`."""
    budget, floor = budget_gb(default_gb), min_free_gb()
    avail = available_gb()
    if avail < floor:
        raise SystemExit(
            f"memguard: {job}: only {avail:.1f} GB available, floor {floor:.1f} GB (CHK_MIN_FREE_GB); not starting"
        )
    if mlx:
        configure_mlx(budget)
    return Guard(job, budget, floor)


def checkpoint() -> None:
    """Loop hook between items; outside `with guard(...)` it only frees the caches."""
    if _current is not None:
        _current.checkpoint()
    else:
        free_caches()


def current() -> Guard | None:
    return _current


def check() -> None:
    """Cheap per-step hook (no cache release): raises `MemoryAbort` when the watchdog tripped."""
    if _current is not None and _current.tripped.is_set():
        raise MemoryAbort(_current.reason)


def run(job: str, main: Callable[[], None], default_gb: float = DEFAULT_BUDGET_GB, mlx: bool = True) -> None:
    """`if __name__ == "__main__": memguard.run("name", main)`."""
    with guard(job, default_gb, mlx):
        main()
