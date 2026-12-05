#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -D CALA_MUSIC_CHECK -o "$out/cala-music" \
    Sources/Cala/MusicCore.swift Tests/CalaTests/MusicTests.swift
"$out/cala-music"
