#!/bin/zsh
# Builds build/Cala.app (universal: Apple silicon + Intel). Every machine-specific value comes from the environment:
#
#   CALA_BUNDLE_ID      bundle identifier                     (default: local.cala)
#   CALA_VERSION        marketing version, e.g. 1.0.0          (default: contents of VERSION)
#   CALA_BUILD_NUMBER   build number                           (default: number of git commits)
#   CALA_ARCHS          architectures                          (default: "arm64 x86_64")
#   CALA_SIGN_IDENTITY  codesign identity; "-" = ad-hoc       (default: -)
#                       e.g. "Developer ID Application: Your Name (TEAMID)" for a release
#   CALA_SENTRY_DSN     where "Report a problem" sends to      (optional; without it reporting is off)
#   CALA_QA_REGULAR     1 = testing only: a normal (Dock) app, so UI-automation tools can drive it. Never for a release.
#   CALA_BUILD_DIR      bundle output directory                (default: build)
#   CALA_UPDATE_TEST    1 = compile in update fixture overrides
#
# Both kinds of build use the hardened runtime and packaging/Cala.entitlements; a Developer ID identity adds a secure
# timestamp. Contents/Helpers/cala-keychain is the prebuilt packaging/Helpers/cala-keychain, copied byte for byte and,
# for ad-hoc builds, never re-signed: its fixed cdhash is what lets the Keychain trust it across Cala updates.
set -euo pipefail
cd "$(dirname "$0")"

# Command Line Tools 27.x ship no SwiftUIMacros plugin, so @State (a macro in the 27 SDK) fails to expand.
# Prefer the 26.5 SDK when it is installed; an SDKROOT from the environment still wins.
if [[ -z "${SDKROOT:-}" && -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
  export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi

BUNDLE_ID=${CALA_BUNDLE_ID:-local.cala}
VERSION=${CALA_VERSION:-$(tr -d '[:space:]' < VERSION)}
BUILD_NUMBER=${CALA_BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}
ARCHS=(${=CALA_ARCHS:-arm64 x86_64})
IDENTITY=${CALA_SIGN_IDENTITY:--}
DSN=${CALA_SENTRY_DSN:-}
BUILD_DIR=${CALA_BUILD_DIR:-build}
FEED_URL=https://github.com/MineiToshio/cala-taskbar/releases/latest/download/latest.json
KEYS=$(<packaging/update-public-keys)
swift_flags=()

xml() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<< "$1"; }
update_test_plist=
if [[ "${CALA_UPDATE_TEST:-}" == 1 ]]; then
  swift_flags=(-Xswiftc -DCALA_UPDATE_TEST)
  KEYS=${CALA_UPDATE_PUBLIC_KEYS-$KEYS}
  FEED_URL=${CALA_UPDATE_FEED_URL-$FEED_URL}
  update_test_plist='<key>CalaUpdateTest</key><true/>'
  if [[ -n "${CALA_UPDATE_TEST_FAULT:-}" ]]; then
    [[ "$CALA_UPDATE_TEST_FAULT" == before-swap || "$CALA_UPDATE_TEST_FAULT" == after-swap ]] ||
      { echo "Invalid CALA_UPDATE_TEST_FAULT" >&2; exit 1; }
    update_test_plist+="<key>CalaUpdateTestFault</key><string>$CALA_UPDATE_TEST_FAULT</string>"
  fi
  for timing in "UpTimeout:${CALA_UPDATE_TEST_UP_TIMEOUT:-}" "IdleSeconds:${CALA_UPDATE_TEST_IDLE_SECONDS:-}"; do
    seconds=${timing#*:}
    [[ -n "$seconds" ]] || continue
    [[ "$seconds" =~ '^[0-9]+(\.[0-9]+)?$' ]] || { echo "Invalid update test timing: $timing" >&2; exit 1; }
    update_test_plist+="<key>CalaUpdateTest${timing%%:*}</key><real>$seconds</real>"
  done
  if [[ "${CALA_UPDATE_TEST_CRASH_AT_LAUNCH:-}" == 1 ]]; then
    update_test_plist+='<key>CalaUpdateTestCrashAtLaunch</key><true/>'
  fi
fi

keys_plist=
key_list=(${=KEYS})
(( ${#key_list} <= 2 )) || { echo "Expected at most two update public keys" >&2; exit 1; }
for key in "${key_list[@]}"; do
  [[ "$key" =~ '^[A-Za-z0-9+/]{43}=$' ]] || { echo "Invalid update public key" >&2; exit 1; }
  keys_plist+="<string>$key</string>"
done
if [[ -n "$keys_plist" ]]; then
  keys_plist="<key>CalaUpdatePublicKeys</key><array>$keys_plist</array>"
fi

# Google Tasks: the installed-app OAuth client (docs/tasks.md). Never committed: read from the environment or from
# ~/.config/cala/google-oauth-client.json. Without it the build works and Tasks says it is unavailable.
google_plist=
google_file=${CALA_GOOGLE_OAUTH_FILE:-$HOME/.config/cala/google-oauth-client.json}
if [[ -z "${CALA_GOOGLE_CLIENT_ID:-}" && -r "$google_file" ]]; then
  CALA_GOOGLE_CLIENT_ID=$(/usr/bin/plutil -extract client_id raw -o - "$google_file")
  CALA_GOOGLE_CLIENT_SECRET=$(/usr/bin/plutil -extract client_secret raw -o - "$google_file")
fi
if [[ -n "${CALA_GOOGLE_CLIENT_ID:-}" ]]; then
  [[ "$CALA_GOOGLE_CLIENT_ID" =~ '^[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com$' ]] ||
    { echo "Invalid Google OAuth client id" >&2; exit 1; }
  [[ "${CALA_GOOGLE_CLIENT_SECRET:-}" =~ '^[A-Za-z0-9_-]{10,}$' ]] || { echo "Invalid Google OAuth client secret" >&2; exit 1; }
  google_plist="<key>CalaGoogleClientID</key><string>$CALA_GOOGLE_CLIENT_ID</string>"
  google_plist+="<key>CalaGoogleClientSecret</key><string>$CALA_GOOGLE_CLIENT_SECRET</string>"
fi

[[ "$BUNDLE_ID" =~ '^[A-Za-z0-9.-]+$' ]] || { echo "CALA_BUNDLE_ID must be letters, digits, dots and hyphens" >&2; exit 1; }
(( ${#BUNDLE_ID} <= 220 )) || { echo "CALA_BUNDLE_ID must be at most 220 characters" >&2; exit 1; }
[[ "$VERSION" =~ '^[0-9]+(\.[0-9]+){0,2}$' ]] || { echo "CALA_VERSION must look like 1.2.3" >&2; exit 1; }
[[ "$BUILD_NUMBER" =~ '^[0-9]+$' ]] || { echo "CALA_BUILD_NUMBER must be an integer" >&2; exit 1; }
if [[ -n "${CALA_BUILD_DIR:-}" ]]; then
  mkdir -p "$BUILD_DIR"
  # Keep SwiftPM's module cache address stable through aliases such as /var and /private/var.
  BUILD_DIR=${BUILD_DIR:A}
  scratch_root="$BUILD_DIR/.build"
else
  scratch_root="$PWD/.build"
fi

LOGIN_FOCUS_ID="$BUNDLE_ID.login-focus"
login_focus_dir="$scratch_root/login-focus"
mkdir -p "$login_focus_dir"
login_focus_bins=()
for arch in "${ARCHS[@]}"; do
  echo "› build cala-login-focus ($arch)"
  swiftc -O -target "$arch-apple-macosx14.0" -module-cache-path "$login_focus_dir/modules" \
    -o "$login_focus_dir/$arch" Sources/Cala/LoginFocusXPC.swift Helpers/cala-login-focus/*.swift
  login_focus_bins+=("$login_focus_dir/$arch")
done
lipo -create "${login_focus_bins[@]}" -output "$login_focus_dir/cala-login-focus"
login_focus_sign=(--options runtime --identifier "$LOGIN_FOCUS_ID")
if [[ "$IDENTITY" != "-" ]]; then login_focus_sign+=(--timestamp); fi
codesign --force --sign "$IDENTITY" "${login_focus_sign[@]}" "$login_focus_dir/cala-login-focus"
login_focus_sum=$(shasum -a 256 < "$login_focus_dir/cala-login-focus")
print -rn -- "${login_focus_sum%% *}" > "$login_focus_dir/sha256"

swift_build() {
  local arch=$1
  shift
  swift build -c release --triple "$arch-apple-macosx14.0" \
    --scratch-path "$scratch_root/$arch" "${swift_flags[@]}" \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __cala_focus_sh -Xlinker "$PWD/packaging/login-focus-admin.sh" \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __cala_focus_sha -Xlinker "$login_focus_dir/sha256" "$@"
}

if (( ${#ARCHS} > 1 )); then
  unsetopt BG_NICE
  pids=()
  for arch in "${ARCHS[@]}"; do
    echo "› swift build ($arch)"
    swift_build "$arch" &
    pids+=($!)
  done
  failed=0
  for (( i = 1; i <= ${#pids}; i++ )); do
    if ! wait "${pids[i]}"; then
      print -u2 "Swift build failed (${ARCHS[i]})"
      failed=1
    fi
  done
  (( failed == 0 )) || exit 1
else
  echo "› swift build (${ARCHS[1]})"
  swift_build "${ARCHS[1]}"
fi

bins=()
update_bins=()
for arch in "${ARCHS[@]}"; do
  bin_dir=$(swift_build "$arch" --show-bin-path)
  bins+=("$bin_dir/Cala")
  update_bins+=("$bin_dir/cala-update")
done

APP="$BUILD_DIR/Cala.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create "${bins[@]}" -output "$APP/Contents/MacOS/Cala"
cp branding/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
mkdir -p "$APP/Contents/Helpers"
cp -X packaging/Helpers/cala-keychain "$APP/Contents/Helpers/cala-keychain"
UPDATE_HELPER="$APP/Contents/Helpers/cala-update"
lipo -create "${update_bins[@]}" -output "$UPDATE_HELPER"
LOGIN_FOCUS_HELPER="$APP/Contents/Helpers/cala-login-focus"
cp -X "$login_focus_dir/cala-login-focus" "$LOGIN_FOCUS_HELPER"
for lang in en es; do
  mkdir -p "$APP/Contents/Resources/$lang.lproj"
  cp "packaging/$lang.lproj/InfoPlist.strings" "$APP/Contents/Resources/$lang.lproj/"
done

cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
<key>CFBundleName</key><string>Cala</string>
<key>CFBundleDisplayName</key><string>Cala</string>
<key>CFBundleExecutable</key><string>Cala</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string><string>es</string></array>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>LSUIElement</key>$([[ -n "${CALA_QA_REGULAR:-}" ]] && echo "<false/><key>CalaQARegular</key><true/>" || echo "<true/>")
<key>NSHighResolutionCapable</key><true/>
${DSN:+<key>CalaSentryDSN</key><string>$(xml "$DSN")</string>}
<key>CalaUpdateFeedURL</key><string>$(xml "$FEED_URL")</string>
$keys_plist
$google_plist
$update_test_plist
<key>NSScreenCaptureUsageDescription</key><string>Cala draws thumbnails of your windows when you hover over an app. Your screen is never recorded or sent.</string>
<key>NSAppleEventsUsageDescription</key><string>Cala asks Finder to count and empty the Trash, and to restart your Mac, only when you ask it to. When Music is enabled, Cala reads and controls playback in Spotify and in Chrome or Brave for YouTube Music.</string>
<key>NSCalendarsFullAccessUsageDescription</key><string>Cala shows your upcoming events in the clock panel and a Join button before video calls. Events stay on this Mac.</string>
<key>NSCalendarsUsageDescription</key><string>Cala shows your upcoming events in the clock panel. Events stay on this Mac.</string>
<key>NSBluetoothAlwaysUsageDescription</key><string>Cala lists and connects your paired Bluetooth devices from the tray.</string>
<key>NSLocationWhenInUseUsageDescription</key><string>Cala uses Location to show Wi-Fi network names and, by default when Weather is enabled, to get an approximate location for the forecast.</string>
<key>NSLocationUsageDescription</key><string>Cala uses Location to show Wi-Fi network names and, by default when Weather is enabled, to get an approximate location for the forecast.</string>
</dict></plist>
PL
plutil -lint -s "$APP/Contents/Info.plist"

HELPER="$APP/Contents/Helpers/cala-keychain"
scripts/verify-keychain-helper.sh "$HELPER"   # the committed bytes, before anything signs around it
if [[ "$IDENTITY" == "-" ]]; then
  # Ad-hoc: a fixed designated requirement keeps macOS permission grants across local rebuilds. No --deep: the helper
  # keeps its own (committed) signature.
  codesign --force --sign - --options runtime --identifier local.cala.update "$UPDATE_HELPER"
  codesign --force --sign - --options runtime --entitlements packaging/Cala.entitlements \
    -r="designated => identifier \"$BUNDLE_ID\"" "$APP"
  scripts/verify-keychain-helper.sh "$HELPER" --cdhash
else
  # Developer ID: every nested binary must carry the identity for notarization. The Keychain then trusts the team id,
  # which is just as stable across updates.
  codesign --force --sign "$IDENTITY" --options runtime --timestamp --identifier local.cala.keychain "$HELPER"
  codesign --force --sign "$IDENTITY" --options runtime --timestamp --identifier local.cala.update "$UPDATE_HELPER"
  codesign --force --sign "$IDENTITY" --options runtime --timestamp --entitlements packaging/Cala.entitlements "$APP"
fi
codesign --verify --strict "$APP"
codesign --verify --strict "$HELPER"
codesign --verify --strict "$UPDATE_HELPER"
codesign --verify --strict "$LOGIN_FOCUS_HELPER"

# The helper serves the app whose CFBundleIdentifier its bundle declares, signed with that identifier, and (when the
# helper has a Team ID) only that team. Anything inconsistent here would leave Mail without its passwords: fail.
sig() { codesign -dvvv "$1" 2>&1 | sed -n "s/^$2=//p"; }
plist_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
[[ "$plist_id" == "$BUNDLE_ID" ]] || { echo "Info.plist id $plist_id != $BUNDLE_ID" >&2; exit 1; }
[[ "$(sig "$APP" Identifier)" == "$BUNDLE_ID" ]] || { echo "app signing identifier $(sig "$APP" Identifier) != $BUNDLE_ID" >&2; exit 1; }
[[ "$(sig "$HELPER" Identifier)" == local.cala.keychain ]] || { echo "helper identifier is $(sig "$HELPER" Identifier)" >&2; exit 1; }
[[ "$(sig "$LOGIN_FOCUS_HELPER" Identifier)" == "$LOGIN_FOCUS_ID" ]] || { echo "Login focus helper identifier mismatch" >&2; exit 1; }
app_team=$(sig "$APP" TeamIdentifier); helper_team=$(sig "$HELPER" TeamIdentifier)
[[ "$(sig "$LOGIN_FOCUS_HELPER" TeamIdentifier)" == "$app_team" ]] || { echo "Login focus helper Team ID mismatch" >&2; exit 1; }
if [[ "$IDENTITY" == "-" ]]; then
  [[ "$app_team" == "not set" && "$helper_team" == "not set" ]] || { echo "ad-hoc build with a Team ID (app $app_team, helper $helper_team)" >&2; exit 1; }
else
  [[ -n "$app_team" && "$app_team" != "not set" && "$helper_team" == "$app_team" ]] || { echo "Team ID mismatch: app ${app_team:-none}, helper ${helper_team:-none}" >&2; exit 1; }
fi
chmod -R go-w "$APP"
echo "Listo: $APP ($VERSION build $BUILD_NUMBER, ${ARCHS[*]}, firma: $([[ $IDENTITY == - ]] && echo ad-hoc || echo "$IDENTITY"))"
