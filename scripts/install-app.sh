#!/bin/bash
# make install-app: build, then replace ~/Applications/chk.app (a running instance is quit first) and link the CLI
# into ~/.local/bin if that directory exists.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
source "$root/scripts/keychain-lib.sh"
if [[ "${CHK_TEST:-}" == "1" ]]; then
  [[ -n "${CHK_APP_OUT:-}" && -n "${CHK_INSTALL_DIR:-}" ]] && under_tmp "$CHK_APP_OUT" && under_tmp "$CHK_INSTALL_DIR" ||
    { echo "install-app: CHK_TEST=1 needs CHK_APP_OUT and CHK_INSTALL_DIR under /tmp or \$TMPDIR" >&2; exit 2; }
fi
"$root/scripts/build-app.sh"
src="${CHK_APP_OUT:-$root/app/.build/chk.app}"
appdir="${CHK_INSTALL_DIR:-$HOME/Applications}"   # tests point these two elsewhere
bindir="${CHK_BIN_DIR:-$HOME/.local/bin}"
dest="$appdir/chk.app"
bid="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$src/Contents/Info.plist")"
if [[ "$bid" == *.test ]]; then
  echo "install-app: refusing to install $src: its bundle id $bid marks a test build (signed from a test keychain or identity). Installing it would put a test certificate behind the real Accessibility entry." >&2
  exit 1
fi
if codesign -dv "$src" 2>&1 | grep -q 'Signature=adhoc' &&
   [[ -n "$(real_hashes)" ]]; then
  echo "install-app: refusing to install an ad-hoc build while the identity \"chk Local Dev\" exists: it would replace the stable signature and make the Accessibility grant stale. Run \`make app\` without CHK_SIGN_IDENTITY=- ." >&2
  exit 1
fi

mkdir -p "$appdir"
exe="$dest/Contents/MacOS/chk"
if pgrep -f "$exe" >/dev/null 2>&1; then
  echo "install-app: quitting the running chk"
  osascript -e 'quit app id "io.github.zindel.chk"' >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -f "$exe" >/dev/null 2>&1 || break; sleep 0.3; done
  pkill -f "$exe" 2>/dev/null || true  # only the installed app's executable, never other processes named chk
fi

tmp="$appdir/.chk.app.new.$$"
rm -rf "$tmp"
ditto "$src" "$tmp"
if [[ -e "$dest" ]]; then
  # atomic swap: the old bundle stays intact until the new one is in place
  mv "$dest" "$appdir/.chk.app.old.$$"
  mv "$tmp" "$dest"
  rm -rf "$appdir/.chk.app.old.$$"
else
  mv "$tmp" "$dest"
fi
echo "install-app: installed $dest"

link="$bindir/chk-cli"
if [[ -d "$bindir" ]]; then
  ln -sfn "$dest/Contents/Helpers/chk-cli" "$link"
  echo "install-app: linked $link -> $dest/Contents/Helpers/chk-cli"
else
  echo "install-app: $bindir does not exist, no chk-cli link made (the nvim plugin finds $dest/Contents/Helpers/chk-cli itself)"
fi
echo "install-app: start it with \`make run-app\`; grant Accessibility in System Settings when asked"
