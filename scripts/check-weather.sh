#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."

if (( $# != 0 && $# != 2 )); then
    print -u2 "usage: $0 [live-forecast.json live-geocoding.json]"
    exit 1
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-weather" \
    Sources/Cala/{WeatherCore,Config,ModulePlan,AppPaths,CalendarText}.swift Checks/Weather/main.swift
"$out/cala-weather" "$@"
