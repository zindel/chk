#!/bin/sh
# Deterministic stand-in for `chk-cli diacritics -` used by the nvim tests: a -> á, bytes otherwise untouched
# (no newline added or removed). STUB_FAIL=1 makes it fail like chk-cli does: input unchanged on stdout,
# a message on stderr, exit 3.
if [ "$STUB_FAIL" = "1" ]; then
  cat
  echo "stub: model missing" >&2
  exit 3
fi
exec perl -CSD -0777 -pe 's/a/\x{e1}/g'
