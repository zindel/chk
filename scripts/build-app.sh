#!/bin/bash
# make app: assemble and sign app/.build/chk.app from the SwiftPM release products.
#
#   Contents/MacOS/chk                                  menu-bar app (LSUIElement)
#   Contents/Helpers/chk-cli                            the CLI (editor integrations call it)
#   Contents/XPCServices/io.github.zindel.chk.inference.xpc
#       Contents/MacOS/chk-inference                    stage A + stage B host (MLX)
#       Contents/Resources/diacritics/{diacritics.mlmodelc,diacritics.dict,diacritics.json}
#       Contents/Resources/mlx-swift_Cmlx.bundle        the Metal shader library of MLX (default.metallib), and
#                                                       swift-transformers_Hub.bundle; `swift build` compiles them
#   Contents/Helpers/*.bundle                           the same two next to chk-cli, which also runs the model in process
#   Contents/Resources/manifest.json                    models/manifest.json: where the app downloads the grammar model from
#
# Signing (inside out: cli, xpc service, app): $CHK_SIGN_IDENTITY, else the identity "chk Local Dev" if the keychain has
# it (`make dev-cert`), else ad hoc "-" (then the Accessibility grant is lost on every rebuild).
# CHK_KEYCHAIN=path selects a keychain; CHK_APP_OUT=path another output location; CHK_HARDENED=0 turns the
# hardened runtime off. A build signed from CHK_KEYCHAIN, or with a "(test)" identity, gets the bundle id
# io.github.zindel.chk.test (and cli id .cli.test): it can never create or match the real app's Accessibility entry.
# The XPC service keeps its id (the app finds it by that name).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
source "$root/scripts/keychain-lib.sh"
model="$root/models/diacritics"
for f in diacritics.mlmodelc diacritics.dict diacritics.json; do
  if [[ ! -e "$model/$f" ]]; then
    echo "build-app: $model/$f is missing: the app bundles the stage A model. Run \`make fetch\` / \`make diac-export\` first." >&2
    exit 1
  fi
done

cd "$root/app"
swift build -c release
bin="$(swift build -c release --show-bin-path)"
for p in chk chk-cli chk-inference; do [[ -x "$bin/$p" ]] || { echo "build-app: $bin/$p missing (swift build failed?)" >&2; exit 1; }; done

# MLX needs its Metal library at run time: SwiftPM builds it into mlx-swift_Cmlx.bundle next to the products.
mlxb="$bin/mlx-swift_Cmlx.bundle"
[[ -f "$mlxb/Contents/Resources/default.metallib" ]] || { echo "build-app: $mlxb/Contents/Resources/default.metallib missing (the Metal toolchain: xcodebuild -downloadComponent MetalToolchain)" >&2; exit 1; }
[[ -f "$root/models/manifest.json" ]] || { echo "build-app: models/manifest.json missing" >&2; exit 1; }

version="$(sed -n 's/.*static let release = "\(.*\)".*/\1/p' Sources/ChkCore/Version.swift)"
[[ -n "$version" ]] || { echo "build-app: cannot read ChkVersion.release" >&2; exit 1; }
out="${CHK_APP_OUT:-$root/app/.build/chk.app}"
if [[ "${CHK_TEST:-}" == "1" ]]; then
  [[ -n "${CHK_APP_OUT:-}" ]] && under_tmp "$out" || { echo "build-app: CHK_TEST=1 needs CHK_APP_OUT under /tmp or \$TMPDIR" >&2; exit 2; }
fi
[[ "$out" == *.app ]] || { echo "build-app: CHK_APP_OUT must end in .app (it is deleted first): $out" >&2; exit 2; }
xpc="$out/Contents/XPCServices/io.github.zindel.chk.inference.xpc"

# which identity signs, and so which bundle id the app gets. The real bundle id is only for the real identity from the
# login keychain (or ad hoc when no "chk Local Dev" exists anywhere); everything else is a test build.
[[ -z "${CHK_KEYCHAIN:-}" || "$(canon_kc "$CHK_KEYCHAIN")" == "$(canon_kc "$(login_kc)")" ]] && is_login_kc=1 || is_login_kc=0
identity="${CHK_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
  if security find-identity -p codesigning ${CHK_KEYCHAIN:+"$CHK_KEYCHAIN"} 2>/dev/null | grep -q "\"$CHK_CERT_NAME\""; then
    identity="$CHK_CERT_NAME"
  elif [[ -n "${CHK_KEYCHAIN:-}" ]] && security find-identity -p codesigning "$CHK_KEYCHAIN" 2>/dev/null | grep -q "\"$CHK_CERT_NAME (test)\""; then
    identity="$CHK_CERT_NAME (test)"
  else
    identity="-"
  fi
fi
sfx=""
[[ $is_login_kc -eq 0 || "$identity" == *"(test)"* ]] && sfx=.test
bundle_id="io.github.zindel.chk$sfx"
cli_id="io.github.zindel.chk.cli$sfx"
[[ -n "$sfx" ]] && echo "build-app: test signing (keychain or identity): bundle id $bundle_id; it refuses to start and to be installed" >&2
if [[ -z "$sfx" && "$identity" == "-" && -n "$(real_hashes)" ]]; then
  echo "build-app: refusing an ad-hoc build while a \"$CHK_CERT_NAME\" certificate exists: it would make the installed app's Accessibility grant stale (unset CHK_SIGN_IDENTITY)." >&2
  exit 2
fi

rm -rf "$out"
mkdir -p "$out/Contents/MacOS" "$out/Contents/Helpers" "$out/Contents/Resources" "$xpc/Contents/MacOS" "$xpc/Contents/Resources/diacritics"
cp "$bin/chk" "$out/Contents/MacOS/chk"
cp "$bin/chk-cli" "$out/Contents/Helpers/chk-cli"
cp "$bin/chk-inference" "$xpc/Contents/MacOS/chk-inference"
cp -R "$model/diacritics.mlmodelc" "$model/diacritics.dict" "$model/diacritics.json" "$xpc/Contents/Resources/diacritics/"
# SwiftPM resource bundles the helper needs at run time: MLX's Metal library (default.metallib) and the fallback tokenizer
# configs of swift-transformers (Bundle.module traps when its bundle is absent). An explicit list: the release directory also
# holds test bundles. A missing one fails the build.
for name in mlx-swift_Cmlx.bundle swift-transformers_Hub.bundle; do
  [[ -d "$bin/$name" ]] || { echo "build-app: $bin/$name is missing (swift build -c release)" >&2; rm -rf "$out"; exit 1; }
  cp -R "$bin/$name" "$xpc/Contents/Resources/"
  cp -R "$bin/$name" "$out/Contents/Helpers/"
done
cp "$root/models/manifest.json" "$out/Contents/Resources/manifest.json"
# app icon: the iconset is drawn by the app binary itself from the glyph's path data (no assets, no network)
iconset="$(mktemp -d)/AppIcon.iconset"
"$bin/chk" --render-icon "$iconset" && iconutil -c icns "$iconset" -o "$out/Contents/Resources/AppIcon.icns" ||
  { echo "build-app: the app icon (chk --render-icon, iconutil) failed" >&2; rm -rf "$out" "$(dirname "$iconset")"; exit 1; }
rm -rf "$(dirname "$iconset")"
cat > "$out/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>CFBundleName</key><string>chk</string>
  <key>CFBundleDisplayName</key><string>chk</string>
  <key>CFBundleExecutable</key><string>chk</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>MIT licence. chk: Čárka, Háček, Kroužek.</string>
</dict></plist>
PLIST
cat > "$xpc/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.zindel.chk.inference</string>
  <key>CFBundleName</key><string>chk-inference</string>
  <key>CFBundleExecutable</key><string>chk-inference</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>XPCService</key><dict><key>ServiceType</key><string>Application</string></dict>
</dict></plist>
PLIST
plutil -lint "$out/Contents/Info.plist" "$xpc/Contents/Info.plist" >/dev/null

# --- signing
kc=()
[[ -n "${CHK_KEYCHAIN:-}" ]] && kc=(--keychain "$CHK_KEYCHAIN")
opts=()
[[ "${CHK_HARDENED:-1}" == "1" ]] && opts+=(--options runtime)
sign() { codesign --force --sign "$identity" ${kc[@]+"${kc[@]}"} ${opts[@]+"${opts[@]}"} "$@"; }
for b in "$out"/Contents/Helpers/*.bundle "$xpc"/Contents/Resources/*.bundle; do sign "$b"; done
sign --identifier "$cli_id" "$out/Contents/Helpers/chk-cli"
sign "$xpc"
sign "$out"
codesign --verify --deep --strict "$out"
if [[ "$identity" == "-" ]]; then
  cat >&2 <<'WARN'
build-app: !! signed AD HOC. The code signature changes with every build, so macOS forgets the Accessibility
build-app: !! permission after every rebuild. Run `make dev-cert` once to get a stable identity ("chk Local Dev").
WARN
fi
leaf="-"
if [[ "$identity" != "-" ]]; then
  read -r leaf cn <<<"$(signed_cert "$out")"
  leaf="${leaf:--}"
  # The real bundle id must carry the real certificate: CN exactly "chk Local Dev", and the leaf the login keychain has.
  if [[ -z "$sfx" ]]; then
    if [[ "${cn:-}" != "$CHK_CERT_NAME" ]] || ! real_hashes | grep -qx "$leaf"; then
      rm -rf "$out"
      echo "build-app: refusing: the app has the real bundle id but is signed with \"${cn:-?}\" (leaf ${leaf:0:12}), which is not the \"$CHK_CERT_NAME\" of the login keychain. The build was deleted." >&2
      exit 2
    fi
  fi
fi
echo "build-app: signed with \"$identity\", leaf ${leaf:0:12}, bundle id $bundle_id"
echo "build-app: $out (version $version, hardened runtime: ${CHK_HARDENED:-1})"
