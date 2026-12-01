#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

file=Sources/Cala/AppMenuSources.swift
if /usr/bin/grep -E '^[[:space:]]*import ' "$file" | /usr/bin/grep -Ev '^import (Foundation|SQLite3)$' | /usr/bin/grep -q .; then
    print -u2 "FAIL $file must only import Foundation and SQLite3"
    exit 1
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-app-menus" "$file" Checks/AppMenus/main.swift
"$out/cala-app-menus"
