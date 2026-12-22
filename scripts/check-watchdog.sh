#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

python3 -E - <<'PY'
import os
import subprocess
import tempfile
import time
from pathlib import Path

source = Path("Sources/Cala/Watchdog.swift").read_text()
script = source.split('private static let script = """', 1)[1].split('"""', 1)[0]
assert '/usr/bin/open "$APP"' in script
script = script.replace('/usr/bin/open "$APP"', 'printf "%s\n" "$APP" >> "$OPEN_LOG"')
with tempfile.TemporaryDirectory(prefix="cala-watchdog-") as tmp:
    root = Path(tmp).resolve()
    (root / "home").mkdir()
    sleep = root / "sleep"
    sleep.write_text('#!/bin/sh\nprintf "%s\\n" "$1" >> "$SLEEP_LOG"\nexec /bin/sleep "$@"\n')
    sleep.chmod(0o700)

    for mode in ("crash", "clean", "off", "update", "legacy-rollback", "loop", "removed", "old-input", "stop"):
        fixture = root / mode
        fixture.mkdir()
        support = fixture / "support"
        support.mkdir()
        opens, sleeps = fixture / "opens", fixture / "sleeps"
        env = {**os.environ, "PATH": f"{root}:/usr/bin:/bin", "HOME": str(root / "home"),
               "OPEN_LOG": str(opens), "SLEEP_LOG": str(sleeps)}
        parent = subprocess.Popen(["/bin/sleep", "30"])
        watch = None
        try:
            if mode in ("clean", "old-input", "removed"):
                (support / f"clean-exit-{parent.pid}").touch()
            if mode == "off":
                (support / "no-relaunch").touch()
            if mode in ("update", "legacy-rollback"):
                (support / "update-rollback").write_text(str(os.getpid()) if mode == "update" else "")
            if mode == "loop":
                (support / "relaunch-times").write_text(f"{int(time.time())}\n" * 3)
            watch = subprocess.Popen(
                ["/bin/sh", "-c", 'trap "" TERM; exec "$@"', "launcher", "/bin/sh", "-c",
                 script, "watchdog", str(parent.pid), str(support), "fixture-app"],
                stdin=subprocess.DEVNULL if mode == "old-input" else subprocess.PIPE,
                stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, env=env)
            if mode == "crash":
                time.sleep(1.3)
                assert watch.poll() is None and not sleeps.exists(), "watchdog must block without polling"
            if mode == "stop":
                watch.stdin.write(b"\n")
            else:
                parent.kill()
                parent.wait(timeout=5)
            if mode == "removed":
                support.rename(fixture / "removed-support")
            if watch.stdin is not None:
                watch.stdin.close()
            assert watch.wait(timeout=8) == 0, (mode, watch.stderr.read())
            assert opens.exists() == (mode == "crash"), mode
            if mode == "crash":
                assert opens.read_text().strip() == "fixture-app"
            if mode == "stop":
                assert parent.poll() is None and not sleeps.exists(), "stop must work while Cala is still running"
            if mode in ("clean", "old-input"):
                assert not (support / f"clean-exit-{parent.pid}").exists(), mode
        finally:
            for child in (parent, watch):
                if child is not None and child.poll() is None:
                    child.kill()
                    child.wait(timeout=5)
print("PASS watchdog waits without polling and honors cleanup, update and relaunch markers")
PY
