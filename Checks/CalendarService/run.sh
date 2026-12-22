#!/bin/zsh
set -eu
cd "$(dirname "$0")/../.."

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# Use a fixture EventKit store and authorization status without accessing macOS calendars.
sed '/^import EventKit$/d' Sources/Cala/CalendarEvents.swift > "$out/CalendarEvents.swift"
swiftc -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/check-calendar" \
    "$out/CalendarEvents.swift" Checks/CalendarService/main.swift
"$out/check-calendar"
