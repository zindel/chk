"""`scripts/memcheck.sh`: the preflight of every model job, run against stubs of `vm_stat`, `sysctl`, `pgrep` and `ps`."""

import os
import stat
import subprocess

import pytest

from chk.paths import REPO

SCRIPT = REPO / "scripts" / "memcheck.sh"
VM_STAT = """Mach Virtual Memory Statistics: (page size of 16384 bytes)
Pages free:                               300000.
Pages inactive:                            100000.
Pages speculative:                          10000.
"""  # 410 000 pages of 16 KiB = 6.3 GiB


@pytest.fixture
def run(tmp_path):
    def stub(name: str, body: str) -> None:
        f = tmp_path / name
        f.write_text("#!/bin/bash\n" + body)
        f.chmod(f.stat().st_mode | stat.S_IXUSR)

    stub("vm_stat", f"cat <<'EOF'\n{VM_STAT}EOF\n")
    stub("sysctl", "echo 17179869184")
    # `pgrep -f <pattern>` lists $F_PIDS, `pgrep -x chk-inference` lists $X_PIDS; `ps -o command= -p N` is $CMD_N, rss $RSS_N
    stub(
        "pgrep",
        'if [ "$1" = -x ]; then echo $X_PIDS; else echo $F_PIDS; case "$*" in *chk-inference*) echo $X_PIDS;; esac; fi | tr " " "\\n"',
    )  # a pattern that names the helper matches its processes, as `pgrep -f` does
    stub(
        "ps",
        'for a; do last=$a; done; case "$*" in *command=*) eval echo \\$CMD_$last;; *rss=*) eval echo \\$RSS_$last;; *) :;; esac',
    )

    def go(need: float = 3, **env) -> subprocess.CompletedProcess:
        e = {
            "PATH": f"{tmp_path}:{os.environ['PATH']}",
            "HOME": str(tmp_path),
            **{k: str(v) for k, v in env.items()},
        }
        return subprocess.run([str(SCRIPT), str(need), "t"], capture_output=True, text=True, env=e)

    return go


def test_it_passes_when_memory_is_available_and_nothing_runs(run):
    assert run().returncode == 0


def test_it_refuses_when_less_than_needed_is_available(run):
    r = run(need=9)
    assert r.returncode == 1 and "only 6.3 GB available" in r.stderr


def test_it_refuses_while_another_model_job_runs(run):
    r = run(F_PIDS="4242", CMD_4242="python -m chk.gec.bakeoff")
    assert r.returncode == 1 and "another chk model job is running" in r.stderr and "4242" in r.stderr


def test_the_prompt_parity_fixture_job_loads_no_weights_and_does_not_count(run):
    assert run(F_PIDS="4242", CMD_4242="python -m chk.gec.promptparity").returncode == 0


def test_an_idle_inference_helper_is_no_job_but_one_with_a_loaded_llm_is(run):
    assert run(X_PIDS="777", RSS_777="40000").returncode == 0  # 40 MB: the app's XPC helper waiting for work
    r = run(X_PIDS="777", RSS_777="2500000")  # 2.4 GB: the grammar model is loaded
    assert r.returncode == 1 and "777" in r.stderr
