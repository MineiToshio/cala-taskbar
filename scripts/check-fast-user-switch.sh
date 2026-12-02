#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-fast-user-switch" \
    Sources/Cala/FastUserSwitchAX.swift Checks/FastUserSwitchAX/main.swift
"$out/cala-fast-user-switch"
