#!/bin/zsh
# Runs the XCTest suite (swift test). release.sh runs it with the other checks, before anything is signed, tagged or
# pushed. Lines starting with "XCTest:" are the ones release.sh shows when it passes.
set -eu
cd "$(dirname "$0")/.."

fail() { print -u2 -r -- "FAIL $1"; exit 1; }

# Left out on purpose, by exact name: these two measure how fast this Mac is, so a busy machine fails them.
left_out=(
    CleanupInteractionTests/testWorktreeInteractionBudgetWith200Rows
    FastDeletionTests/testTenThousandFilesComparedWithRM
)
skips=()
for test in $left_out; do
    /usr/bin/grep -q "func ${test#*/}(" "Tests/CalaTests/${test%/*}.swift" ||
        fail "$test is left out by this check but no longer exists. Update the list."
    skips+=(--skip "^CalaTests\\.$test\$")
done

# XCTest ships with Xcode, not with the Command Line Tools.
if [[ -z "${DEVELOPER_DIR:-}" ]] && ! xcrun --find xctest >/dev/null 2>&1; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
xcrun --find xctest >/dev/null 2>&1 || fail 'swift test cannot run: XCTest was not found. Install Xcode.'
# The same SDK choice as build.sh.
if [[ -z "${SDKROOT:-}" && -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]]; then
    export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
fi

# release.sh runs the checks from a new temporary copy each time, and SwiftPM rebuilds everything when the path
# changes. Mirror the package to a fixed place, rewriting only the files whose contents differ.
cache="$HOME/Library/Caches/cala/xctest"
mkdir -p "$cache/src"
zmodload zsh/system
: >> "$cache/lock"
zsystem flock -t 3600 -f lock_fd "$cache/lock" || fail 'Another run of this check is still using its build folder.'
/usr/bin/rsync -rlc --delete --exclude .DS_Store Package.swift Sources Tests docs "$cache/src/"
package=(--package-path "$cache/src" --scratch-path "$cache/build")

sandbox=$(mktemp -d "${TMPDIR:-/tmp}/cala-xctest.XXXXXXXX")
sandbox=${sandbox:A}
trap 'rm -rf "$sandbox"' EXIT
mkdir "$sandbox/home" "$sandbox/tmp"
log="$sandbox/test.log"
# The errors in the log or, after a crash or a failed link, which may name none, its last lines.
show_cause() { /usr/bin/grep -E 'error:' "$log" | head -n 25 | /usr/bin/grep . >&2 || tail -n 25 "$log" >&2; }

if ! xcrun swift build "${package[@]}" --build-tests > "$log" 2>&1; then
    show_cause
    fail 'swift test cannot run: the tests do not build.'
fi

# The tests get their own HOME and temporary folder. The opt-in measurement of the real home stays off.
# Foundation spells a HOME under /private/var or /private/tmp as /var or /tmp. Those are symbolic links, and Cleanup
# does not follow one to reach the home. Through the Data volume the same folder has no link in its path.
home=/System/Volumes/Data$sandbox/home
[[ -d $home ]] || fail "swift test cannot run: $home does not exist."
code=0
env -u CALA_CLEANUP_TIMING HOME="$home" CFFIXED_USER_HOME="$home" TMPDIR="$sandbox/tmp/" \
    xcrun swift test "${package[@]}" --skip-build "${skips[@]}" > "$log" 2>&1 || code=$?

# The last "Executed" line is the total of the whole run.
summary=$(/usr/bin/grep -E 'Executed [0-9]+ tests?, with ' "$log" | tail -n 1 |
    /usr/bin/sed -E 's/^[[:space:]]*//; s/ \([0-9]+ unexpected\).*//') || true
if (( code != 0 )) || [[ "$summary" != 'Executed '[1-9]*' 0 failures' ]]; then
    show_cause
    [[ -z "$summary" ]] || print -u2 -r -- "$summary"
    fail "swift test failed (exit $code)."
fi

print -r -- "XCTest: $summary"
print -r -- "XCTest: ${#left_out} speed-dependent tests left out: ${(j:, :)left_out}"
# Tests that skip themselves are counted in the summary. Name them too.
/usr/bin/sed -nE "s/^Test Case '-\[CalaTests\.([^ ]+) ([^]]+)\]' skipped.*/XCTest: skipped itself: \1\/\2/p" "$log"
