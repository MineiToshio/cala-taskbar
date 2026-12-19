#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

core=Sources/Cala/StartupItemsCore.swift
scan=Sources/Cala/StartupItemsScan.swift
signing=Sources/Cala/StartupItemsSigning.swift

guard_imports() {
    local source=$1 allowed=$2
    if /usr/bin/grep -E '^[[:space:]]*(@[[:alnum:]_]+[[:space:]]+)*import([[:space:]]|$)' "$source" |
        /usr/bin/grep -Env "^import ($allowed)$"; then
        print -u2 "FAIL unexpected import in $source"
        exit 1
    fi
}
guard_imports "$core" Foundation
guard_imports "$scan" 'Foundation|Darwin'
guard_imports "$signing" 'Foundation|Security'

if /usr/bin/grep -nE '\b(Process|NSTask|posix_spawn|execv|launchctl|removeItem|trashItem|unlink|rmdir|rename|moveItem|copyItem|createFile|FileHandle\(forWriting|SMAppService)\b|\.write\(' "$core" "$scan" "$signing"; then
    print -u2 'FAIL startup scanner must be read-only'
    exit 1
fi

for source in Sources/Cala/StartupItems{Service,Views}.swift; do
    [[ -f $source ]] || continue
    if /usr/bin/grep -nE '\b(Process|NSTask|posix_spawn|launchctl|removeItem|trashItem|recycle)\b' "$source" ||
        /usr/bin/grep -nF 'NSWorkspace.shared.open(' "$source" | /usr/bin/grep -Ev 'activityMonitor|consoleApp'; then
        print -u2 "FAIL unexpected action in $source"
        exit 1
    fi
done

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-startup" \
    "$core" "$scan" "$signing" Sources/Cala/CalendarText.swift Checks/Startup/main.swift
args=(Checks/Startup/fixtures)
if [[ $(uname -m) == x86_64 ]]; then
    cp "$out/cala-startup" "$out/signed-original"
    /usr/bin/codesign --force --sign - "$out/signed-original"
    args+=("$out/signed-original")
fi
"$out/cala-startup" "${args[@]}"
