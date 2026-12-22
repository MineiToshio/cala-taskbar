#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

python3 - <<'PY'
import json
import os
import subprocess
import tempfile
from pathlib import Path

uninstall = Path("scripts/uninstall.sh").read_text()
dock = uninstall.split("# Dock and menu bar:", 1)[1].split("for agent in ", 1)[0].split("\n", 1)[1]
with tempfile.TemporaryDirectory(prefix="cala-lifecycle-") as tmp:
    root = Path(tmp).resolve()
    home = root / "home"
    assert home != root and home.is_relative_to(root)
    support = home / "Library" / "Application Support"
    cala = support / "Cala"
    cala.mkdir(parents=True)
    config = cala / "config.json"
    env = {**os.environ, "HOME": str(home), "SUPPORT": str(support)}
    harness = r'''
defaults() {
    if [[ "$1" == read ]]; then
        case "$3" in
            autohide) echo "$TEST_AUTOHIDE";;
            autohide-delay) [[ -n "$TEST_DELAY" ]] && echo "$TEST_DELAY";;
        esac
    else
        print -r -- "$*"
    fi
}
killall() { print -r -- "restart $*"; }
'''
    for name, saved, pending, autohide, delay, writes in [
        ("retired", False, False, "1", "1000", []),
        ("user-edited", True, True, "1", "0.30", []),
        ("delay-absent", True, True, "1", "", []),
        ("no-longer-adopted", True, False, "0", "1000", []),
        ("owned", True, True, "1", "1000", ["autohide", "autohide-delay"]),
        ("legacy", True, None, "1", "1000", ["autohide", "autohide-delay"]),
        ("native-toggle", True, True, "0", "1000", ["autohide-delay"]),
        ("adopted", True, False, "1", "250.25", ["autohide", "autohide-delay"]),
    ]:
        record = {"hideNativeDock": True, "dockBackupSaved": saved,
                  "dockBackupAutohide": True, "dockBackupDelay": 0.4}
        if pending is not None:
            record["dockOverridePending"] = pending
        config.write_text(json.dumps(record))
        result = subprocess.run(["/bin/zsh", "-f", "-c", harness + dock],
                                env={**env, "TEST_AUTOHIDE": autohide, "TEST_DELAY": delay},
                                capture_output=True, text=True)
        operations = result.stdout.splitlines()
        assert result.returncode == 0 and not result.stderr, (name, result)
        assert [op.split()[2] for op in operations if op.startswith(("write ", "delete "))] == writes, (name, operations)
        assert operations.count("restart Dock") == bool(writes), (name, operations)
print("PASS standalone uninstall restores only owned Dock values")
PY
