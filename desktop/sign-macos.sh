#!/usr/bin/env bash
set -euo pipefail
umask 077

archive=${1:?expected the tested macOS archive}
output=${2:?expected the signed archive path}
image=${3:?expected the disk image path}
: "${MACOS_CERTIFICATE_P12:?configure the Developer ID certificate}"
: "${MACOS_CERTIFICATE_PASSWORD:?configure the certificate password}"
: "${MACOS_SIGNING_IDENTITY:?configure the Developer ID Application identity}"
: "${MACOS_NOTARY_KEY:?configure the App Store Connect API key}"
: "${MACOS_NOTARY_KEY_ID:?configure the API key ID}"
: "${MACOS_NOTARY_ISSUER:?configure the API issuer ID}"

work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/allonsy-sign.XXXXXX")
keychain="$work/signing.keychain-db"
cleanup() {
  if [[ -e "$keychain" ]]; then security delete-keychain "$keychain" >/dev/null 2>&1 || true; fi
  rm -r -- "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

package="$work/package"
mkdir "$package"
tar -xzf "$archive" -C "$package"
app="$package/Allonsy.app"
cli="$package/bin/allonsy"
test -x "$app/Contents/MacOS/Allonsy"
test -x "$app/Contents/MacOS/allonsy-engine"
test -x "$cli"

printf '%s' "$MACOS_CERTIFICATE_P12" | base64 -D > "$work/certificate.p12"
printf '%s' "$MACOS_NOTARY_KEY" | base64 -D > "$work/notary.p8"
password=$(openssl rand -hex 24)
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$work/certificate.p12" -k "$keychain" -P "$MACOS_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null

sign=(codesign --keychain "$keychain" --sign "$MACOS_SIGNING_IDENTITY" --force --timestamp --options runtime)
"${sign[@]}" "$cli"
"${sign[@]}" "$app/Contents/MacOS/allonsy-engine"
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>com.apple.security.cs.disable-library-validation</key><true/></dict></plist>' > "$work/yt-dlp.plist"
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>com.apple.security.cs.allow-jit</key><true/></dict></plist>' > "$work/deno.plist"
helpers="$app/Contents/Helpers"
# PyInstaller unpacks yt-dlp's native libraries at runtime. Deno uses V8 JIT.
"${sign[@]}" --entitlements "$work/yt-dlp.plist" "$helpers/yt-dlp"
"${sign[@]}" --entitlements "$work/deno.plist" "$helpers/deno"
"${sign[@]}" "$helpers/ffmpeg" "$helpers/ffprobe"
"${sign[@]}" "$app"
codesign --verify --deep --strict --all-architectures "$app"

notarize() {
  xcrun notarytool submit "$1" --key "$work/notary.p8" \
    --key-id "$MACOS_NOTARY_KEY_ID" --issuer "$MACOS_NOTARY_ISSUER" \
    --wait --timeout 20m --output-format json > "$work/result.json"
  python3 - "$work/result.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    result = json.load(source)
if result.get("status") != "Accepted":
    raise SystemExit(f"Apple notarization status: {result.get('status')}. Submission ID: {result.get('id')}.")
PY
}

ditto -c -k --keepParent "$package" "$work/submission.zip"
notarize "$work/submission.zip"
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --deep --strict "$app"
codesign --verify --strict "$cli"
tar -czf "$output" -C "$package" LICENSE Allonsy.app bin/allonsy
bash "$(dirname -- "$0")/package-macos.sh" "$app" "$image"
codesign --keychain "$keychain" --sign "$MACOS_SIGNING_IDENTITY" --timestamp "$image"
notarize "$image"
xcrun stapler staple "$image"
xcrun stapler validate "$image"
codesign --verify --strict "$image"
