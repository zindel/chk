#!/bin/bash
# make filter-test: byte-exactness of `chk-cli diacritics -` (the filter the editor integrations pipe text through),
# against the real model, in-process (CHK_NO_APP=1). Skipped without models/diacritics.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cli="${1:-$(cd "$root/app" && swift build --show-bin-path)/chk-cli}"
[[ -x "$cli" && -f "$root/models/diacritics/diacritics.json" ]] || { echo "filter-test: no chk-cli or model, skipped"; exit 0; }
export CHK_NO_APP=1 CHK_DIACRITICS_MODEL="$root/models/diacritics"
fail=0
# check <name> <input printf format> <expected printf format>
check() {
  local got want
  got="$(printf "$2" | "$cli" diacritics - | xxd -p)"
  want="$(printf "$3" | xxd -p)"
  if [[ "$got" == "$want" ]]; then echo "ok   $1"; else echo "FAIL $1: got $got want $want"; fail=1; fi
}
check "nothing to restore: bytes as they were"        'x y z'                       'x y z'
check "no trailing newline added"                      'Zitra'                       'Z\xc3\xadtra'
check "trailing newline and spaces kept"               'Zitra  \n'                   'Z\xc3\xadtra  \n'
check "CRLF kept"                                      'Zitra\r\nbude\r\n'           'Z\xc3\xadtra\r\nbude\r\n'
check "lone CR kept"                                   'Zitra\rbude'                 'Z\xc3\xadtra\rbude'
check "BOM kept, nothing restored"                     '\xef\xbb\xbfx y\n'           '\xef\xbb\xbfx y\n'
check "BOM kept, text restored"                        '\xef\xbb\xbfZitra\n'         '\xef\xbb\xbfZ\xc3\xadtra\n'
check "NFD input, nothing restored: untouched"         'e\xcc\x81 x'                 'e\xcc\x81 x'
check "empty input"                                    ''                            ''
# invalid UTF-8: the input comes back unchanged, exit status 1
tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
set +e
printf 'ab\xff\xfecd' | "$cli" diacritics - >"$tmp" 2>/dev/null; rc=$?
set -e
if [[ "$(xxd -p <"$tmp")" == "$(printf 'ab\xff\xfecd' | xxd -p)" && "$rc" == 1 ]]; then echo "ok   invalid UTF-8: echoed, exit 1"; else echo "FAIL invalid UTF-8 (rc $rc)"; fail=1; fi
exit $fail
