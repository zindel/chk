import threading
import time

import pytest

from chk import memguard
from chk.memguard import Guard

VM_STAT = """Mach Virtual Memory Statistics: (page size of 16384 bytes)
Pages free:                                     4016.
Pages active:                                 419447.
Pages inactive:                               418603.
Pages speculative:                               118.
Pages wired down:                             108790.
"""


def make(
    rss=lambda: 1.0,
    avail=lambda: 10.0,
    budget=6.0,
    floor=1.5,
    interval=0.01,
    grace=5.0,
    hard_exit=lambda c: None,
):
    return Guard("test", budget, floor, rss, avail, interval, grace, hard_exit)


def test_vm_stat_available_is_free_inactive_speculative_pages():
    assert memguard.parse_vm_stat(VM_STAT) == pytest.approx((4016 + 418603 + 118) * 16384 / 1024**3)


def test_sample_names_the_reason():
    assert make().sample() is None
    assert "over the budget of 6.0 GB" in make(rss=lambda: 6.5).sample()
    assert "only 1.0 GB of memory is available" in make(avail=lambda: 1.0).sample()


def test_watchdog_trips_and_checkpoint_raises_then_the_exit_is_nonzero():
    state = {"avail": 10.0}
    g = make(avail=lambda: state["avail"])
    with pytest.raises(SystemExit) as e, g:
        memguard.checkpoint()  # fine
        state["avail"] = 0.5
        assert g.tripped.wait(2)
        memguard.checkpoint()
    assert e.value.code == memguard.EXIT_CODE
    assert memguard.current() is None


def test_item_loop_stops_on_abort_and_resumes_without_repeating_items(tmp_path):
    out = tmp_path / "items.jsonl"
    items = list(range(10))

    def job(trip_after: int | None):
        done = {int(x) for x in out.read_text().split()} if out.exists() else set()
        n = {"seen": 0}

        def avail():  # memory collapses once `trip_after` items were written in this run
            return 0.1 if trip_after is not None and n["seen"] >= trip_after else 10.0

        with make(avail=avail):
            with out.open("a") as fh:
                for i in items:
                    if i in done:
                        continue
                    memguard.checkpoint()
                    if n["seen"] >= (trip_after or 99):
                        time.sleep(0.2)  # let the watchdog sample
                        memguard.checkpoint()
                    fh.write(f"{i}\n")
                    fh.flush()
                    n["seen"] += 1

    with pytest.raises(SystemExit) as e:
        job(3)
    assert e.value.code == 75
    assert out.read_text().split() == ["0", "1", "2"]
    job(None)
    assert out.read_text().split() == [str(i) for i in items]  # nothing twice, nothing lost


def test_hard_exit_when_the_loop_does_not_react():
    codes = []
    fired = threading.Event()
    g = make(rss=lambda: 99.0, grace=0.05, hard_exit=lambda c: (codes.append(c), fired.set()))
    with g:
        assert fired.wait(2)  # the loop never calls checkpoint()
    assert codes == [memguard.EXIT_CODE]


def test_guard_refuses_to_start_below_the_floor(monkeypatch):
    monkeypatch.setattr(memguard, "available_gb", lambda: 0.4)
    with pytest.raises(SystemExit, match="not starting"):
        memguard.guard("job", mlx=False)


def test_budget_and_floor_come_from_the_environment(monkeypatch):
    monkeypatch.setenv("CHK_MEM_GB", "3.5")
    monkeypatch.setenv("CHK_MIN_FREE_GB", "2")
    monkeypatch.setattr(memguard, "available_gb", lambda: 8.0)
    g = memguard.guard("job", default_gb=9, mlx=False)
    assert (g.budget, g.floor) == (3.5, 2.0)
    monkeypatch.delenv("CHK_MEM_GB")
    assert memguard.guard("job", default_gb=9, mlx=False).budget == 9.0


def test_mps_watermark_is_the_budget_share_of_the_machine(monkeypatch):
    for name in ("PYTORCH_MPS_HIGH_WATERMARK_RATIO", "PYTORCH_MPS_LOW_WATERMARK_RATIO"):
        monkeypatch.setenv(name, "x")  # so that monkeypatch restores the real state afterwards
        monkeypatch.delenv(name)
    monkeypatch.setattr(memguard, "total_gb", lambda: 16.0)
    memguard.configure_mps(4.0)
    import os

    assert float(os.environ["PYTORCH_MPS_HIGH_WATERMARK_RATIO"]) == pytest.approx(0.25)
    assert float(os.environ["PYTORCH_MPS_LOW_WATERMARK_RATIO"]) == pytest.approx(0.2)
