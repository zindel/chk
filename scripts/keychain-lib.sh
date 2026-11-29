# Shared by dev-cert.sh, build-app.sh, install-app.sh and doctor.sh (sourced). Read-only helpers around `security`.

CHK_CERT_NAME="chk Local Dev"

# canon_kc PATH: absolute, symlinks resolved, without a "-db" suffix (security accepts login.keychain and
# login.keychain-db for the same file). Empty output if PATH is not absolute.
canon_kc() {
  local p="$1"
  [[ "$p" == /* ]] || return 1
  [[ -e "$p" ]] && p="$(realpath "$p" 2>/dev/null || echo "$p")"  # a symlink to the login keychain is the login keychain
  local d b
  d="$(cd "$(dirname "$p")" 2>/dev/null && pwd -P)" || d="$(dirname "$p")"
  b="$(basename "$p")"
  b="${b%-db}"
  echo "$d/$b"
}

# login_kc: the login keychain. CHK_LOGIN_KEYCHAIN and CHK_SEARCH_KEYCHAINS (below) are honoured only under CHK_TEST=1,
# for the tests of these scripts; outside of it they are ignored.
test_login() { [[ "${CHK_TEST:-}" == "1" && -n "${CHK_LOGIN_KEYCHAIN:-}" ]]; }
login_kc() {
  if test_login; then echo "$CHK_LOGIN_KEYCHAIN"; else echo "$HOME/Library/Keychains/login.keychain-db"; fi
}

# short_leaves: SHA-1 lines on stdin -> "aaaaaaaaaaaa,bbbbbbbbbbbb"
short_leaves() { cut -c1-12 | paste -sd, -; }

# signed_cert APP: "sha1 CN" of the leaf certificate APP is signed with (nothing when it is not signed with one)
signed_cert() {
  local t; t="$(mktemp -d)"
  (cd "$t" && codesign -d --extract-certificates "$1" >/dev/null 2>&1) || true
  if [[ -f "$t/codesign0" ]]; then
    local sha cn
    sha="$(/usr/bin/openssl x509 -inform der -in "$t/codesign0" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f')"
    cn="$(/usr/bin/openssl x509 -inform der -in "$t/codesign0" -noout -subject -nameopt multiline | sed -n 's/^ *commonName *= //p')"
    echo "$sha $cn"
  fi
  rm -rf "$t"
}

# under_tmp PATH: PATH (canonical) is under /tmp or $TMPDIR
under_tmp() {
  local p; p="$(canon_kc "$1")" || return 1
  case "$p" in /tmp/*|/private/tmp/*) return 0 ;; esac
  local t; t="$(canon_kc "${TMPDIR:-/tmp}/x")"; t="${t%/x}"
  [[ "$p" == "$t"/* ]]
}

# real_hashes: where the real identity is looked for by every script (ad-hoc refusal, post-sign check): the search list
# (in tests with CHK_LOGIN_KEYCHAIN: that keychain only)
real_hashes() { if test_login; then exact_hashes "$CHK_LOGIN_KEYCHAIN"; else exact_hashes; fi; }

# exact_hashes [KEYCHAIN]: SHA-1 (lower case) of every certificate whose label is exactly $CHK_CERT_NAME, with or
# without a private key, on the search list or in KEYCHAIN. `find-certificate -c` is a prefix match, so the label is
# compared here.
exact_hashes() { exact_entries "$@" | awk '{print $1}' | sort -u; }

# exact_entries [KEYCHAIN]: "sha1 keychain-path" per matching certificate (under CHK_TEST=1 the "search list" can be
# replaced by CHK_SEARCH_KEYCHAINS, a space separated list)
exact_entries() {
  local kcs=()
  if [[ -n "${1:-}" ]]; then kcs=("$1")
  elif [[ "${CHK_TEST:-}" == "1" && -n "${CHK_SEARCH_KEYCHAINS:-}" ]]; then read -r -a kcs <<<"$CHK_SEARCH_KEYCHAINS"; fi
  security find-certificate -a -c "$CHK_CERT_NAME" -Z ${kcs[@]+"${kcs[@]}"} 2>/dev/null | awk -v want="\"labl\"<blob>=\"$CHK_CERT_NAME\"" '
    /^SHA-1 hash:/ { h = tolower($3) }
    /^keychain: / { k = $0; sub(/^keychain: "/, "", k); sub(/"$/, "", k) }
    index($0, want) && substr($0, index($0, want)) == want { print h, k }'
}

# is_system_kc PATH: the login or System keychain, anything on the search list, the default keychain, or anything under
# a Keychains directory. These are never touched by test tooling.
is_system_kc() {
  local k; k="$(canon_kc "$1")" || return 0
  local sys
  case "$k" in "$(canon_kc "$HOME/Library/Keychains")"/*|/Library/Keychains/*|/System/Library/Keychains/*) return 0 ;; esac
  [[ "$k" == "$(canon_kc "$(login_kc)")" ]] && return 0
  while IFS= read -r sys; do
    sys="${sys//\"/}"; sys="${sys#"${sys%%[![:space:]]*}"}"
    [[ -n "$sys" && "$k" == "$(canon_kc "$sys")" ]] && return 0
  done < <({ security list-keychains -d user; security list-keychains -d system; security default-keychain; } 2>/dev/null)
  return 1
}
