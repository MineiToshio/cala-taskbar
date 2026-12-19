#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."
python3 Checks/UsagePace/passive-claude.py

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-statusline" \
    Sources/Cala/{ClaudeStatusLine,Config,WeatherCore,ModulePlan,CalendarText,AppPaths}.swift Checks/ClaudeStatusLine/main.swift
"$out/cala-statusline"
