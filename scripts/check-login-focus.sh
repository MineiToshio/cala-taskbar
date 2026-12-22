#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# == 0 ]]; then
    /bin/sh -n packaging/login-focus-admin.sh
    /bin/zsh -n packaging/login-focus-admin.sh
    out=$(mktemp -d /private/tmp/cala-login-focus-check.XXXXXXXX)
    trap 'rm -rf "$out"' EXIT
    swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/check" \
        Helpers/cala-login-focus/RecentUsers.swift Sources/Cala/{LoginFocusHelper,LoginFocusXPC}.swift Checks/LoginFocus/main.swift
    "$out/check" "$out"
    python3 -E Checks/LoginFocus/installer.py "$out"
    exit
fi

[[ $# == 2 && "$1" == --bundle ]] || { print -u2 "usage: $0 [--bundle path/to/Cala.app]"; exit 1; }
app=$2
signature_field() { codesign -dvv "$1" 2>&1 | sed -n "s/^$2=//p"; }

bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
service="$bundle_id.login-focus"
program="$app/Contents/Helpers/cala-login-focus"
[[ -x "$program" && ! -e "$app/Contents/Library/LaunchDaemons" ]]
[[ "$(lipo -archs "$program")" == "$(lipo -archs "$app/Contents/MacOS/Cala")" ]]

codesign --verify --deep --strict "$app"
codesign --verify --all-architectures --strict "$program"
[[ "$(signature_field "$program" Identifier)" == "$service" ]]
[[ "$(signature_field "$program" TeamIdentifier)" == "$(signature_field "$app" TeamIdentifier)" ]]
python3 -E - "$app/Contents/MacOS/Cala" "$program" <<'PY'
import hashlib
from pathlib import Path
import re
import subprocess
import sys
import tempfile

app, helper = sys.argv[1:]
archs = subprocess.check_output(["lipo", "-archs", app], text=True).split()
script = Path("packaging/login-focus-admin.sh").read_bytes()
expected = {"__cala_focus_sh": script, "__cala_focus_sha": hashlib.sha256(Path(helper).read_bytes()).hexdigest().encode()}
with tempfile.TemporaryDirectory() as directory:
    for arch in archs:
        binary = Path(app)
        if len(archs) > 1:
            binary = Path(directory) / arch
            subprocess.run(["lipo", app, "-thin", arch, "-output", binary], check=True)
        contents = binary.read_bytes()
        commands = subprocess.check_output(["otool", "-l", binary], text=True)
        for section, data in expected.items():
            match = re.search(rf"sectname {section}\s+segname __TEXT\s+addr \S+\s+size (0x\w+)\s+offset (\d+)", commands)
            assert match, f"{arch}: missing {section}"
            size, offset = int(match[1], 16), int(match[2])
            assert contents[offset:offset + size] == data, f"{arch} {section}: embedded contents differ"
PY
print "PASS signed universal helper and embedded installer and digest"
