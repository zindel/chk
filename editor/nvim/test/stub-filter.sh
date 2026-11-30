#!/bin/sh
# Deterministic stand-in for `chk-cli <mode> -` used by the nvim tests. diacritics: a -> á; grammar: e -> é (so a test
# can tell which mode was called). Bytes otherwise untouched (no newline added or removed). The mode is argv[1] and
# argv[2] must be `-`. STUB_FAIL=1 makes it fail like chk-cli does: input unchanged on stdout, a message on stderr,
# exit 3. STUB_LOG=file appends the argv.
[ -n "$STUB_LOG" ] && echo "$*" >> "$STUB_LOG"
if [ "$STUB_FAIL" = "1" ]; then
  cat
  echo "stub: model missing" >&2
  exit 3
fi
if [ "$2" != "-" ]; then
  cat
  echo "stub: expected '<mode> -', got '$*'" >&2
  exit 4
fi
if [ "$1" = "grammar" ]; then
  exec perl -CSD -0777 -pe 's/e/\x{e9}/g'
fi
exec perl -CSD -0777 -pe 's/a/\x{e1}/g'
