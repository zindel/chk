#!/usr/bin/env bash
# Preflight for jobs that load a model: scripts/memcheck.sh <need-GB> <job-name>
# Refuses to start when (a) the available memory (free + inactive + speculative pages) is below <need-GB>, or
# (b) another chk model job is already running (never two at once). Prints the top memory users and names a running
# VM / browser, because on 2026-11-29 a model job next to a VM ended in a kernel panic.
# CHK_SKIP_MEMCHECK=1 overrides it (for humans only).
set -u
need="${1:?usage: memcheck.sh <need-GB> <job-name>}"
job="${2:?usage: memcheck.sh <need-GB> <job-name>}"

if [ "${CHK_SKIP_MEMCHECK:-0}" = 1 ]; then
  echo "memcheck: $job: CHK_SKIP_MEMCHECK=1, not checking" >&2
  exit 0
fi

vm=$(vm_stat)
page=$(printf '%s\n' "$vm" | sed -n 's/.*page size of \([0-9]*\) bytes.*/\1/p')
pages=$(printf '%s\n' "$vm" | awk -F: '/^Pages (free|inactive|speculative)/ {gsub(/[ .]/, "", $2); s += $2} END {print s}')
avail=$(awk -v p="$pages" -v z="$page" 'BEGIN {printf "%.1f", p * z / 1073741824}')
total=$(awk -v b="$(sysctl -n hw.memsize)" 'BEGIN {printf "%.0f", b / 1073741824}')

fail=0
echo "memcheck: $job needs ${need} GB, ${avail} GB of ${total} GB are available" >&2
if awk -v a="$avail" -v n="$need" 'BEGIN {exit !(a < n)}'; then
  echo "memcheck: REFUSED: only ${avail} GB available, $job needs ${need} GB. Close something (a VM?) or wait." >&2
  fail=1
fi

# other chk model jobs (this script's own process tree is excluded by pid)
mine=" $$ $PPID "
others=""
add() { others="$others
  $1 $(ps -o command= -p "$1" | cut -c1-110)"; }
for pid in $(pgrep -f 'chk\.gec\.|chk\.diacritics\.(train|evaluate|export|parity|erroranalysis|infer)|chk\.eval\.(baselines|calibrate)|chk-cli (bench|grammar|shared-batch|edit-batch)'); do
  case "$mine" in *" $pid "*) continue ;; esac
  case "$(ps -o command= -p "$pid")" in *chk.gec.promptparity*) continue ;; esac  # tokenizers only, no weights
  add "$pid"
done
# the app's XPC helper idles at a few MB and is no job; with an LLM loaded it is one
for pid in $(pgrep -x chk-inference); do
  [ "$(ps -o rss= -p "$pid" | tr -d ' ')" -gt 512000 ] && add "$pid"
done
if [ -n "$others" ]; then
  echo "memcheck: REFUSED: another chk model job is running (one at a time):$others" >&2
  fail=1
fi

if [ "$fail" = 1 ] || [ "${CHK_MEMCHECK_VERBOSE:-0}" = 1 ]; then
  echo "memcheck: top memory users (GB):" >&2
  ps -axo rss=,comm= | sort -rn | head -8 | awk '{r = $1; $1 = ""; printf "  %5.1f %s\n", r / 1048576, $0}' >&2
  big=$(ps -axo comm= | grep -E 'prl_vm_app|com\.apple\.Virtualization\.VirtualMachine|qemu|UTM|VirtualBoxVM|Google Chrome$|Google Chrome Helper' | sed 's|.*/||' | sort | uniq -c | sort -rn | head -5)
  [ -n "$big" ] && printf 'memcheck: running VM / browser processes:\n%s\n' "$big" >&2
fi
exit "$fail"
