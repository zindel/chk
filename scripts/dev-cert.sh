#!/bin/bash
# make dev-cert: a self-signed code-signing certificate "chk Local Dev" in your login keychain, so every rebuild of
# chk.app gets the same designated requirement and macOS keeps the Accessibility grant (an ad-hoc signature changes
# with every build and loses it). Run it once, by hand: it asks for your login password, which `security` needs to
# let codesign use the key without a prompt (set-key-partition-list). Idempotent: an existing certificate of that
# name, with or without its key, anywhere on the search list, is kept.
#
#   scripts/dev-cert.sh [--keychain PATH] [--name NAME] [--password-env VAR] [--replace]
#   scripts/dev-cert.sh --check [--keychain PATH]
#
# --check                read-only, never prompts: prints "leaf <sha1>" for every "chk Local Dev" certificate (on the
#                        search list, or in PATH); exit 0 if there is one, 1 if none
# --keychain PATH        an absolute path to a keychain other than the login keychain (tests use a throwaway one in
#                        /tmp, with CHK_TEST=1); the identity is then named "chk Local Dev (test)" unless --name says
#                        otherwise, so it can never be mistaken for the real one
# --replace              delete every "chk Local Dev" certificate in the keychain and create a new one (prints old and
#                        new leaf; the Accessibility grant is then stale: run `make ax-reset`)
# CHK_TEST=1             tests of these scripts: only keychains under /tmp (or $TMPDIR) that are not on the search list
#                        and not the login/default keychain are accepted
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
source "$here/keychain-lib.sh"

real_name="$CHK_CERT_NAME"
name=""
login="$(login_kc)"
keychain="$login"
keychain_given=0
pwvar=""
replace=0
check=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --keychain) keychain="$2"; keychain_given=1; shift 2 ;;
    --name) name="$2"; shift 2 ;;
    --password-env) pwvar="$2"; shift 2 ;;
    --replace) replace=1; shift ;;
    --check) check=1; shift ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done

if [[ $check -eq 1 ]]; then
  target=""; [[ $keychain_given -eq 1 ]] && target="$keychain"
  hashes="$(exact_hashes "$target")"
  [[ -n "$hashes" ]] || { echo "absent"; exit 1; }
  while read -r h; do echo "leaf $h"; done <<<"$hashes"
  exit 0
fi

if [[ $keychain_given -eq 1 ]]; then
  [[ "$keychain" == /* ]] || { echo "dev-cert: --keychain needs an absolute path (a bare name would land in ~/Library/Keychains)" >&2; exit 2; }
  keychain="$(canon_kc "$keychain")"
fi
is_login=0
[[ "$(canon_kc "$keychain")" == "$(canon_kc "$login")" ]] && is_login=1
if [[ "${CHK_TEST:-}" == "1" ]]; then
  if [[ $is_login -eq 1 ]] || is_system_kc "$keychain"; then
    echo "dev-cert: CHK_TEST=1 refuses the login, default and search-list keychains and anything under ~/Library/Keychains: $keychain" >&2
    exit 2
  fi
  under_tmp "$keychain" || { echo "dev-cert: CHK_TEST=1 only accepts keychains under /tmp or \$TMPDIR: $keychain" >&2; exit 2; }
fi
# security takes the file name; "-db" is how it exists on disk
kc_file="$keychain"; [[ -e "$kc_file" ]] || kc_file="$keychain-db"
[[ $is_login -eq 1 ]] && kc_file="$login"
target=""; [[ $is_login -eq 1 ]] || target="$kc_file"  # "" = the search list
[[ -n "$name" ]] || { [[ $is_login -eq 1 ]] && name="$real_name" || name="$real_name (test)"; }

# The real certificate must exist once (for the login keychain: anywhere on the search list; for a test keychain: in it), with or without its key. Leave it alone unless
# --replace.
old_hashes=""
if [[ "$name" == "$real_name" ]]; then
  old_hashes="$(exact_hashes "$target")"
  # a copy on another keychain of the search list (System, a second login ...) cannot be removed from here: refuse
  # before anything is deleted
  if [[ $replace -eq 1 ]]; then
    other="$(exact_entries |
      while read -r h k; do [[ -n "$k" && "$(canon_kc "$k")" != "$(canon_kc "$kc_file")" ]] && echo "$k" || true; done | sort -u)"
    if [[ -n "$other" ]]; then
      echo "dev-cert: --replace refused: \"$real_name\" also exists in $(echo "$other" | paste -sd, -), which this script does not change. Remove that copy in Keychain Access first." >&2
      exit 1
    fi
  fi
  if [[ -n "$old_hashes" && $replace -eq 0 ]]; then
    echo "dev-cert: \"$real_name\" already exists on the keychain search list (leaf $(echo "$old_hashes" | short_leaves)); nothing to do."
    echo "dev-cert: to replace it, run with --replace (then \`make ax-reset\` and grant Accessibility again)."
    exit 0
  fi
fi

# The password first, and checked: a typo must not leave an imported identity without the partition list (codesign
# would then show a GUI prompt on every signing, and a rerun would say "nothing to do"), nor a deleted one.
if [[ -n "$pwvar" ]]; then
  kcpass="${!pwvar}"
else
  read -r -s -p "keychain password (so codesign can use the key without prompts): " kcpass
  echo
fi
security unlock-keychain -p "$kcpass" "$kc_file" || { echo "dev-cert: wrong keychain password" >&2; exit 1; }

if [[ -n "$old_hashes" ]]; then
  echo "dev-cert: replacing \"$real_name\", old leaf $(echo "$old_hashes" | short_leaves)"
  while read -r h; do
    H="$(echo "$h" | tr a-f A-F)"
    security delete-identity -Z "$H" "$kc_file" >/dev/null 2>&1 || security delete-certificate -Z "$H" "$kc_file" >/dev/null 2>&1 || true
  done <<<"$old_hashes"
  if [[ -n "$(exact_hashes "$kc_file")" ]]; then
    echo "dev-cert: \"$real_name\" is still in $keychain after the delete: remove it in Keychain Access" >&2
    exit 1
  fi
fi

if security find-identity -p codesigning "$kc_file" 2>/dev/null | grep -q "\"$name\""; then
  echo "dev-cert: identity \"$name\" already in $keychain"
else
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  cat > "$work/openssl.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
  # /usr/bin/openssl (LibreSSL): its PKCS#12 output is what `security import` accepts; a Homebrew OpenSSL 3 may
  # come first on PATH and write a format macOS rejects.
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$work/key.pem" -out "$work/cert.pem" \
    -config "$work/openssl.cnf" 2>/dev/null
  p12pass="chk-$(/usr/bin/openssl rand -hex 8)"
  /usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -name "$name" -out "$work/id.p12" \
    -passout "pass:$p12pass"
  security import "$work/id.p12" -k "$kc_file" -P "$p12pass" -T /usr/bin/codesign >/dev/null
  echo "dev-cert: imported \"$name\" into $keychain"
fi

# Without this codesign asks for the keychain password through a GUI dialog on every signing. Only the key of our
# identity (-l label): the command replaces the partition list of every key it matches. Idempotent, so it also
# repairs an earlier run that stopped after the import.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -l "$name" -k "$kcpass" "$kc_file" >/dev/null
echo "dev-cert: the key may be used by codesign without prompts"

# Trust is not needed to sign (measured, see docs): codesign signs with an untrusted self-signed identity, and the
# designated requirement pins the leaf certificate hash. Verify with: codesign -d -r- app/.build/chk.app
new_line="$(security find-identity -p codesigning "$kc_file" | grep "\"$name\"" | head -1 || true)"
echo "$new_line"
if [[ -n "$old_hashes" ]]; then
  echo "dev-cert: leaf $(echo "$old_hashes" | short_leaves) -> $(exact_hashes "$kc_file" | short_leaves)."
  echo "dev-cert: the Accessibility entry of the installed app is now stale: run \`make ax-reset\`, reinstall, grant again."
fi
