#!/bin/bash
# make signing-test: the rules that keep a test signature away from the real app's Accessibility entry
# (dev-cert.sh, build-app.sh, install-app.sh). Throwaway keychains under /tmp and CHK_TEST=1 only; against the real
# login keychain it runs nothing but the read-only `dev-cert.sh --check`. Nothing is installed. Every helper gets
# </dev/null and a time limit, so a regressed prompt fails the test instead of hanging. Skipped without
# models/diacritics (the build cases need the bundled model).
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
[[ -f "$root/models/diacritics/diacritics.json" ]] || { echo "signing-test: no model, skipped"; exit 0; }
export CHK_TEST=1 TP=pw
(cd "$root/app" && swift build -c release >/dev/null 2>&1) || { echo "signing-test: swift build failed"; exit 1; }  # once, outside any limit
T="$(mktemp -d /tmp/chk-signing-test.XXXXXX)"
K1="$T/k1.keychain-db"; K2="$T/k2.keychain-db"; K3="$T/k3.keychain-db"
trap 'for k in "$K1" "$K2" "$K3"; do security delete-keychain "$k" >/dev/null 2>&1; done; rm -rf "$T"' EXIT
export CHK_SEARCH_KEYCHAINS="$K2"  # hermetic: the "search list" of the scripts is K2, not this machine's
for k in "$K1" "$K2" "$K3"; do security create-keychain -p pw "$k" && security set-keychain-settings "$k"; done
fail=0
ok()  { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
# run_t SECONDS cmd...: stdin /dev/null, output in $T/out, status 124 after the time limit (the whole process group dies)
run_t() {
  local secs="$1"; shift
  set -m
  "$@" </dev/null >"$T/out" 2>&1 &
  set +m
  local pid=$! n=0
  while kill -0 "$pid" 2>/dev/null; do
    if (( n >= secs * 10 )); then kill -9 -- "-$pid" 2>/dev/null; kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi
    sleep 0.1; n=$((n + 1))
  done
  wait "$pid"
}
expect() { local n="$1"; shift; if run_t 300 "$@"; then ok "$n"; else bad "$n (status $?)"; sed 's/^/     /' "$T/out"; fi; }
refused() { # name pattern cmd...: fails with that message
  local n="$1" pat="$2"; shift 2
  run_t 300 "$@"; local rc=$?
  if [[ $rc -eq 0 || $rc -eq 124 ]]; then bad "$n (status $rc)"; sed 's/^/     /' "$T/out"
  elif grep -q "$pat" "$T/out"; then ok "$n"; else bad "$n: wrong message"; sed 's/^/     /' "$T/out"; fi
}
dc="$root/scripts/dev-cert.sh"

# 1. what CHK_TEST=1 refuses, under every spelling of the real keychains
refused "login keychain (default)" "refuses" "$dc"
refused "login keychain, spelled without -db" "refuses" "$dc" --keychain "$HOME/Library/Keychains/login.keychain"
refused "bare keychain name" "absolute path" "$dc" --keychain login.keychain-db
refused "a path under ~/Library/Keychains" "refuses" "$dc" --keychain "$HOME/Library/Keychains/chk-test.keychain-db"
ln -s "$HOME/Library/Keychains/login.keychain-db" "$T/link.keychain-db"
refused "symlink to the login keychain" "refuses" "$dc" --keychain "$T/link.keychain-db"
refused "a keychain outside /tmp" "only accepts" "$dc" --keychain "$HOME/chk-signing-test-never-created.keychain-db"
run_t 60 "$dc" --check --keychain "$K1"; [[ $? -eq 1 ]] && ok "--check: absent in an empty keychain" || bad "--check: absent in an empty keychain"

# 2. test identity: named (test), the real name is not created by default
expect "dev-cert imports the test identity" "$dc" --keychain "$K1" --password-env TP
security find-identity -p codesigning "$K1" | grep -q '"chk Local Dev (test)"' && ok "named (test)" || bad "named (test)"
run_t 60 "$dc" --check --keychain "$K1"; [[ $? -eq 1 ]] && ok "--check does not count a (test) certificate as the real one" || bad "--check counted a (test) certificate"

# 3. the real name in a throwaway keychain: exists once, --replace needs the right password and replaces every copy
expect "real-named certificate in K2 (explicit --name)" "$dc" --keychain "$K2" --name "chk Local Dev" --password-env TP
leaf1="$("$dc" --check --keychain "$K2" </dev/null | awk '{print $2}')"
[[ ${#leaf1} -eq 40 ]] && ok "--check prints the leaf" || bad "--check prints the leaf ($leaf1)"
expect "second run changes nothing" "$dc" --keychain "$K2" --name "chk Local Dev" --password-env TP
grep -q "nothing to do" "$T/out" && ok "…and says so" || bad "…and says so"
[[ "$("$dc" --check --keychain "$K2" </dev/null | wc -l)" -eq 1 ]] && ok "still one certificate" || bad "still one certificate"
refused "--replace with a wrong password" "wrong keychain password" env TP=wrong "$dc" --keychain "$K2" --name "chk Local Dev" --replace --password-env TP
[[ "$("$dc" --check --keychain "$K2" </dev/null | awk '{print $2}')" == "$leaf1" ]] && ok "the old certificate survived the wrong password" || bad "the old certificate was deleted"
expect "--replace with the right password" "$dc" --keychain "$K2" --name "chk Local Dev" --replace --password-env TP
leaf2="$("$dc" --check --keychain "$K2" </dev/null | awk '{print $2}')"
[[ ${#leaf2} -eq 40 && "$leaf2" != "$leaf1" ]] && ok "new leaf after --replace" || bad "new leaf after --replace ($leaf1 -> $leaf2)"
grep -q "make ax-reset" "$T/out" && ok "…with the ax-reset hint" || bad "…with the ax-reset hint"
# a certificate without its key still counts as existing (import only the certificate)
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=chk Local Dev" -keyout "$T/k.pem" -out "$T/c.pem" 2>/dev/null
security import "$T/c.pem" -k "$K3" >/dev/null 2>&1
run_t 60 "$dc" --check --keychain "$K3"; [[ $? -eq 0 ]] && ok "--check sees a certificate without its key" || bad "--check sees a certificate without its key"

# 4. build-app: test builds, the real bundle id only with the login keychain's own certificate
export CHK_APP_OUT="$T/app.app"
bid() { /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$CHK_APP_OUT/Contents/Info.plist"; }
expect "build from a test keychain" env CHK_KEYCHAIN="$K1" "$root/scripts/build-app.sh"
[[ "$(bid)" == "io.github.zindel.chk.test" ]] && ok ".test bundle id" || bad "bundle id $(bid)"
grep -q 'signed with "chk Local Dev (test)", leaf [0-9a-f]\{12\}' "$T/out" && ok "prints identity and leaf" || bad "prints identity and leaf"
codesign -dv "$CHK_APP_OUT/Contents/Helpers/chk-cli" >"$T/cs" 2>&1; grep -q '^Identifier=io.github.zindel.chk.cli.test$' "$T/cs" && ok "helper id has .test" || bad "helper id has .test"
# only the resource bundles the helper needs (not the test bundles of the release directory), next to chk-cli and in the XPC service
want=$'mlx-swift_Cmlx.bundle\nswift-transformers_Hub.bundle'
for d in "$CHK_APP_OUT/Contents/Helpers" "$CHK_APP_OUT"/Contents/XPCServices/*/Contents/Resources; do
  have="$(cd "$d" && ls -d *.bundle 2>/dev/null | sort)"
  [[ "$have" == "$want" ]] && ok "bundles in ${d#$CHK_APP_OUT/}: exactly the two the helper needs" || bad "bundles in ${d#$CHK_APP_OUT/}: $(echo $have)"
done
run_t 10 "$CHK_APP_OUT/Contents/MacOS/chk"; rc=$?
[[ $rc -eq 3 ]] && grep -q "test build" "$T/out" && ok "the .test build refuses to start (exit 3)" || bad "the .test build did not refuse (status $rc)"
refused "install-app refuses the .test bundle" "marks a test build" env CHK_KEYCHAIN="$K1" CHK_INSTALL_DIR="$T/inst" CHK_BIN_DIR="$T/bin" "$root/scripts/install-app.sh"
[[ ! -e "$T/inst" ]] && ok "nothing was created or installed" || bad "install dir exists"
# a "real" build whose certificate is not chk Local Dev: K3 as the login keychain, identity named otherwise
expect "other-named identity in K3" "$dc" --keychain "$K3" --name "other dev" --password-env TP
refused "real bundle id with another certificate is refused and deleted" "refusing" \
  env CHK_LOGIN_KEYCHAIN="$K3" CHK_KEYCHAIN="$K3" CHK_SIGN_IDENTITY="other dev" "$root/scripts/build-app.sh"
[[ ! -e "$CHK_APP_OUT" ]] && ok "the refused build is gone" || bad "the refused build is still there"
refused "ad-hoc build refused while the login keychain has chk Local Dev" "ad-hoc build" \
  env CHK_LOGIN_KEYCHAIN="$K2" CHK_SIGN_IDENTITY=- "$root/scripts/build-app.sh"
expect "ad-hoc build allowed when the login keychain has none" env CHK_LOGIN_KEYCHAIN="$K1" CHK_SIGN_IDENTITY=- "$root/scripts/build-app.sh"
[[ "$(bid)" == "io.github.zindel.chk" ]] && ok "ad-hoc build gets the real id" || bad "ad-hoc bundle id $(bid)"
refused "…and install refuses it while chk Local Dev exists" "ad-hoc build" \
  env CHK_LOGIN_KEYCHAIN="$K2" CHK_SIGN_IDENTITY=- CHK_INSTALL_DIR="$T/inst" CHK_BIN_DIR="$T/bin" "$root/scripts/install-app.sh"
unset CHK_APP_OUT

# 4b. the test switches only work under CHK_TEST=1; --replace refuses a copy it cannot remove
expect "CHK_LOGIN_KEYCHAIN is ignored without CHK_TEST: no real bundle id" \
  env -u CHK_TEST CHK_APP_OUT="$T/x.app" CHK_LOGIN_KEYCHAIN="$K3" CHK_KEYCHAIN="$K3" CHK_SIGN_IDENTITY="other dev" "$root/scripts/build-app.sh"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$T/x.app/Contents/Info.plist")" == "io.github.zindel.chk.test" ]] && ok "…it is a .test build" || bad "…it got the real bundle id"
refused "CHK_TEST=1 needs CHK_APP_OUT" "needs CHK_APP_OUT" env -u CHK_APP_OUT "$root/scripts/build-app.sh"
refused "CHK_TEST=1 refuses CHK_APP_OUT outside /tmp" "needs CHK_APP_OUT" env CHK_APP_OUT="$HOME/chk-never.app" "$root/scripts/build-app.sh"
refused "install-app under CHK_TEST=1 needs a /tmp install dir" "needs CHK_APP_OUT and CHK_INSTALL_DIR" env CHK_APP_OUT="$T/y.app" CHK_INSTALL_DIR="$HOME/chk-never" "$root/scripts/install-app.sh"
refused "--replace refuses a copy on another search-list keychain" "also exists in .*k3" \
  env CHK_SEARCH_KEYCHAINS="$K2 $K3" "$dc" --keychain "$K2" --name "chk Local Dev" --replace --password-env TP
[[ "$("$dc" --check --keychain "$K2" </dev/null | awk '{print $2}')" == "$leaf2" ]] && ok "…and deleted nothing" || bad "…but deleted something"

# 5. the real machine: read-only
"$dc" --check </dev/null >/dev/null 2>&1; echo "--   login keychain has chk Local Dev: $([[ $? -eq 0 ]] && echo yes || echo no) (read-only check)"
exit $fail
