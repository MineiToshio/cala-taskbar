#!/bin/zsh
# Sends a file (.dmg or .zip) to Apple's notary service, waits for the verdict and staples the ticket.
# Credentials are selected by these environment variables (first form found wins):
#
#   CALA_NOTARY_PROFILE                         a keychain profile made once with
#                                               `xcrun notarytool store-credentials <name>`   (recommended)
#   CALA_NOTARY_KEY + CALA_NOTARY_KEY_ID + CALA_NOTARY_ISSUER    App Store Connect API key (.p8 path) — for CI
#
# Usage: scripts/notarize.sh build/Cala-1.0.0.dmg
set -euo pipefail
file=${1:?usage: notarize.sh <file.dmg|file.zip>}
[[ -f "$file" ]] || { echo "No such file: $file" >&2; exit 1; }

auth=()
if [[ -n "${CALA_NOTARY_PROFILE:-}" ]]; then
  auth=(--keychain-profile "$CALA_NOTARY_PROFILE")
elif [[ -n "${CALA_NOTARY_KEY:-}" && -n "${CALA_NOTARY_KEY_ID:-}" && -n "${CALA_NOTARY_ISSUER:-}" ]]; then
  auth=(--key "$CALA_NOTARY_KEY" --key-id "$CALA_NOTARY_KEY_ID" --issuer "$CALA_NOTARY_ISSUER")
else
  echo "No notarization credentials. Create a profile with xcrun notarytool store-credentials and set CALA_NOTARY_PROFILE (see docs/release.md)." >&2
  exit 2
fi

echo "› notarytool submit $file"
out=$(xcrun notarytool submit "$file" "${auth[@]}" --wait --output-format json)
print -r -- "$out"
verdict=$(print -r -- "$out" | /usr/bin/plutil -extract status raw -o - - 2>/dev/null || true)
if [[ "$verdict" != "Accepted" ]]; then
  id=$(print -r -- "$out" | /usr/bin/plutil -extract id raw -o - - 2>/dev/null || true)
  echo "Notarization failed ($verdict). Details: xcrun notarytool log $id <same credentials>" >&2
  exit 1
fi
case "$file" in
  *.zip) echo "(a .zip cannot be stapled; staple the .app inside it)";;
  *) xcrun stapler staple "$file"; xcrun stapler validate "$file";;
esac
echo "Notarizado: $file"
