#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

rules=(Sources/Cala/SystemRules.swift Sources/Cala/RestartRules.swift Sources/Cala/Formatting.swift)
for file in "${rules[@]}" Sources/Cala/PanelPolicy.swift; do
    if /usr/bin/grep -E '^[[:space:]]*import ' "$file" | /usr/bin/grep -qv '^import Foundation$'; then
        print -u2 "FAIL $file must only import Foundation"
        exit 1
    fi
done
# The switcher's tap thread runs this file, and AppKit and Carbon's input sources only work on the main thread.
if /usr/bin/grep -nE '^[[:space:]]*(@preconcurrency[[:space:]]+)?import (AppKit|Cocoa|Carbon|SwiftUI)|NSEvent|TIS[A-Z]|TSM[A-Z]' Sources/Cala/SwitcherKeys.swift; then
    print -u2 "FAIL Sources/Cala/SwitcherKeys.swift must not use AppKit or Text Input Sources"
    exit 1
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-panel" \
    Sources/Cala/{PanelPolicy,MenuTracking,SessionActivity,SessionEventTap,SwitcherKeys}.swift Checks/PanelDismiss/main.swift
"$out/cala-panel"

swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-rules" "${rules[@]}" \
    Sources/Cala/CalendarText.swift Checks/SystemRules/main.swift
"$out/cala-rules"
