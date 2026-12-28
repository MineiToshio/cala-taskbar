#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

python3 -E - <<'PY'
import json
import os
import re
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

cleanup = uninstall.split("for agent in ", 1)[1].split("\ndone\n", 1)[1].split('\ndefaults delete "$ID"', 1)[0]
lifecycle = Path("Sources/Cala/Lifecycle.swift").read_text().split("enum Uninstaller {", 1)[1]
assert "let dockRestored = DockControl.restoreForUninstall(store)" in lifecycle
assert "let removeSupport = dockRestored && loginRemoved && menuBarRestored" in lifecycle
assert "let folders = (removeSupport ? [support, legacy] : [])" in lifecycle
print("PASS app uninstall requires Dock restoration before removing Application Support")

# Only the confirmed uninstall may delete the saved sign-ins: nothing else in the app can reach that code.
sources = {path: path.read_text() for path in Path("Sources").rglob("*.swift")}
def users(name):
    return sorted(path.name for path, text in sources.items() for _ in range(len(re.findall(rf"\b{name}\b", text))))
assert users(r"Uninstaller\.\w+") == ["SupportSettings.swift"], users(r"Uninstaller\.\w+")
assert "role: .destructive) { Uninstaller.confirmAndRun(store: store) }" in Path("Sources/Cala/Settings/SupportSettings.swift").read_text()
for name, owner in [("credentialRemovalForUninstall", "MailService.swift"), ("disconnectForUninstall", "TasksService.swift"),
                    ("removeForUninstall", "ProjectsKeychain.swift"), (r"UninstallCredentials\.remove", None)]:
    assert users(name) == sorted(filter(None, ["Lifecycle.swift", owner])), (name, users(name))
    assert len(re.findall(rf"\b{name}\b", lifecycle)) == 1, name
confirm, rest = lifecycle.split("private static func run(store: ConfigStore) {", 1)
asked = confirm.split("guard alert.runModal() == .alertSecondButtonReturn else { return }", 1)
assert len(asked) == 2 and "run(store: store)" not in asked[0] and "run(store: store)" not in rest
print("PASS updates, quitting and turning modules off cannot delete saved sign-ins")
helper = lifecycle.split('let script = """', 1)[1].split('"""', 1)[0]
with tempfile.TemporaryDirectory(prefix="cala-uninstall-") as tmp:
    root = Path(tmp).resolve()
    for route in ("shell", "app"):
        for mode in ("kept", "absent", "empty", "legacy"):
            home = root / f"{route}-{mode}"
            support = home / "Library" / "Application Support"
            cala = support / "Cala"
            legacy = support / "MacTaskbar"
            folder = legacy if mode == "legacy" else cala
            assert all(path != root and path.is_relative_to(root) for path in (home, cala, legacy))
            folder.mkdir(parents=True)
            if mode != "legacy":
                legacy.symlink_to(cala)
            (folder / ".log").touch()
            (folder / "settings").mkdir()
            backups = folder / "Worktree Backups"
            to_keep = ("draft.bundle", "draft.json", "draft.keep", "COMMIT_EDITMSG-task.txt")
            if mode != "absent":
                backups.mkdir()
            if mode in ("kept", "legacy"):
                for name in to_keep:
                    (backups / name).write_text(name)
            env = {**os.environ, "HOME": str(home), "SUPPORT": str(support)}
            if route == "shell":
                command = ["/bin/zsh", "-f", "-c", cleanup]
            else:
                exited = subprocess.Popen(["/usr/bin/true"])
                assert exited.wait(timeout=5) == 0
                command = ["/bin/sh", "-c", helper, "cala-uninstall", str(exited.pid), str(cala), str(legacy), "--"]
            result = subprocess.run(command, env=env, check=True, timeout=10, capture_output=True, text=True)
            if route == "shell":
                assert (str(backups) in result.stdout) == (mode in ("kept", "legacy")), (mode, result.stdout)
            if mode in ("kept", "legacy"):
                assert list(folder.iterdir()) == [backups], (route, mode)
                assert {p.read_text() for p in backups.iterdir()} == set(to_keep), (route, mode)
            else:
                assert not folder.exists(), (route, mode)
            if mode != "legacy":
                assert not legacy.is_symlink(), (route, mode)
print("PASS both uninstall paths keep worktree copies and remove other support files")

web_cleanup = uninstall.split('\ndefaults delete "$ID" 2>/dev/null\n', 1)[1].split("\nfor app in ", 1)[0]
with tempfile.TemporaryDirectory(prefix="cala-uninstall-web-") as tmp:
    root = Path(tmp).resolve()
    for route in ("shell", "app"):
        home = root / route
        library = home / "Library"
        web_data = [library / "HTTPStorages" / "local.cala",
                    library / "HTTPStorages" / "local.cala.binarycookies",
                    library / "WebKit" / "local.cala"]
        other = library / "WebKit" / "local.other"
        assert all(path != root and path.is_relative_to(root) for path in [home, other, *web_data])
        for path in [web_data[0], web_data[2], other]:
            path.mkdir(parents=True)
            (path / "fixture").touch()
        web_data[1].touch()
        env = {**os.environ, "HOME": str(home), "ID": "local.cala"}
        if route == "shell":
            command = ["/bin/zsh", "-f", "-c", web_cleanup]
        else:
            exited = subprocess.Popen(["/usr/bin/true"])
            assert exited.wait(timeout=5) == 0
            command = ["/bin/sh", "-c", helper, "cala-uninstall", str(exited.pid), "--", *map(str, web_data)]
        subprocess.run(command, env=env, check=True, timeout=10)
        assert not any(path.exists() for path in web_data) and (other / "fixture").exists(), route
print("PASS uninstall removes Cala web session data")

# Stub only a failed move; successful moves use two local bundles and an occupied Trash.
move_start = uninstall.index("\nfor app in ")
if uninstall[:move_start].endswith("\nfailed=0"):
    move_start -= len("\nfailed=0")
trash_block = uninstall[move_start:].replace("/Applications/Cala.app ", '"$SHARED/Cala.app" ', 1)
with tempfile.TemporaryDirectory(prefix="cala-uninstall-trash-") as tmp:
    root = Path(tmp).resolve()
    for fail in (False, True):
        home = root / str(fail)
        shared = home / "Shared"
        local_app = home / "Applications" / "Cala.app"
        shared_app = shared / "Cala.app"
        trash = home / ".Trash"
        assert all(path != root and path.is_relative_to(root) for path in [home, shared_app, local_app, trash])
        for app, data in [(local_app, "local"), (shared_app, "shared"), (trash / "Cala.app", "prior")]:
            app.mkdir(parents=True)
            (app / "fixture").write_text(data)
        stub = r'''
mv() {
    if [[ "$TEST_FAIL" == "True" && "$1" == "$SHARED/Cala.app" ]]; then
        print -u2 -r -- "mv: $1: Permission denied"
        return 1
    fi
    /bin/mv "$@"
}
'''
        result = subprocess.run(["/bin/zsh", "-f", "-c", stub + trash_block], capture_output=True, text=True,
                                env={**os.environ, "HOME": str(home), "SHARED": str(shared),
                                     "ID": "local.cala", "TEST_FAIL": str(fail)})
        assert result.returncode == int(fail) and ("Cala desinstalada" in result.stdout) != fail, result
        assert ("Keychain Access" in result.stdout) != fail, result
        assert not local_app.exists() and shared_app.exists() == fail
        assert {p.read_text() for p in trash.glob("*/fixture")} == ({"prior", "local"} if fail else {"prior", "local", "shared"})
        if fail:
            assert str(shared_app) in result.stderr
print("PASS standalone uninstall handles Trash name collisions and reports failed moves")

install = Path("install.sh").read_text()
after_publish = install.split("\npublish\n", 1)[1].split('\nif ! rm -rf "$LEGACY_DIR/', 1)[0]
harness = r'''
set -euo pipefail
PB=mock_plistbuddy
mock_plistbuddy() { [[ "$MODE" != migration ]]; }
launchctl() { :; }
pgrep() { return 1; }
pkill() {
    [[ -f "$HOME/Library/Application Support/Cala/relaunch-pending" ]]
    print quit >> "$HOME/calls"
}
open() {
    print open >> "$HOME/calls"
    if [[ "$MODE" == retry ]]; then
        [[ -f "$HOME/first-open" ]] && return 0
        touch "$HOME/first-open"
    fi
    return 1
}
defaults() {
    if [[ "$1" == read ]]; then
        print -r -- "$TEST_DELAY"
    else
        print -r -- "$*" >> "$HOME/calls"
    fi
}
killall() { print -r -- "restart $*" >> "$HOME/calls"; }
'''
with tempfile.TemporaryDirectory(prefix="cala-install-relaunch-") as tmp:
    root = Path(tmp).resolve()
    for mode, pending, delay, status in [
        ("migration", True, "1000", 1),
        ("retry", True, "1000", 0),
        ("owned", True, "1000.0", 1),
        ("user-delay", True, "0.4", 1),
        ("released", False, "1000", 1),
    ]:
        home = root / mode
        support = home / "Library" / "Application Support" / "Cala"
        old_plist, plist, dest = home / "old.plist", home / "current.plist", home / "Applications" / "Cala.app"
        assert all(path != root and path.is_relative_to(root) for path in [home, support, old_plist, plist, dest])
        support.mkdir(parents=True)
        config = support / "config.json"
        original = json.dumps({"dockOverridePending": pending})
        config.write_text(original)
        if mode == "migration":
            old_plist.touch()
        (home / "calls").touch()
        result = subprocess.run(["/bin/zsh", "-f", "-c", harness + after_publish], capture_output=True, text=True,
                                env={**os.environ, "HOME": str(home), "OLD_PLIST": str(old_plist), "PLIST": str(plist),
                                     "DEST": str(dest), "uid": str(os.getuid()), "MODE": mode, "TEST_DELAY": delay})
        calls = (home / "calls").read_text().splitlines()
        expected = [] if mode == "migration" else ["quit", "quit", "open", "open"]
        if mode == "owned":
            expected += ["delete com.apple.dock autohide-delay", "restart Dock"]
        assert result.returncode == status and calls == expected, (mode, result.returncode, calls, result.stderr)
        assert config.read_text() == original
print("PASS installer retries relaunch and gives the Dock back if both attempts fail")
PY

# The app's own Uninstaller, crash-report offer and Trash count, compiled against stand-ins for the system, the accounts
# and the Keychain.
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
{
    print 'import Foundation'
    /usr/bin/sed -n '/^enum Uninstaller {$/,/^}$/p' Sources/Cala/Lifecycle.swift
    print 'extension CrashReporter {'
    /usr/bin/sed -n '/^    private static func offer(_ crash: Crash) {$/,/^    }$/p' Sources/Cala/Feedback.swift
    print '    static func offerForCheck(_ crash: Crash) { offer(crash) }\n}\nextension TrashService {'
    /usr/bin/sed -n '/^    static func count(_ done: @escaping (Int?, Bool) -> Void) {$/,/^    }$/p' Sources/Cala/Overflow.swift
    print '}'
} > "$out/Uninstaller.swift"
swiftc -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-uninstall" \
    "$out/Uninstaller.swift" Sources/Cala/UninstallCredentials.swift Checks/Uninstall/{Fakes,main}.swift
"$out/cala-uninstall" "$out/home"

python3 -E - "$out/QuitCode.swift" <<'PY'
import sys
from pathlib import Path

app = Path("Sources/Cala/main.swift").read_text()
relaunch = Path("Sources/Cala/Lifecycle.swift").read_text().split("enum Relaunch {", 1)[1]
hook = next(line for line in app.splitlines() if line.strip() == "ProjectsService.shared.neon.shutdown()")
quit = "    func applicationShouldTerminate(" + app.split("    func applicationShouldTerminate(", 1)[1].split("    func applicationWillTerminate(", 1)[0]
source = "        let source = DispatchSource.makeSignalSource(signal: SIGTERM" + app.split("        let source = DispatchSource.makeSignalSource(signal: SIGTERM", 1)[1].split("        source.resume()\n", 1)[0]
update = "    static func quitForUpdate() {" + relaunch.split("    static func quitForUpdate() {", 1)[1].split("\n    }\n", 1)[0] + "\n    }\n"
Path(sys.argv[1]).write_text(f"""import AppKit
final class AppDelegate: NSObject, NSApplicationDelegate {{
    private var receivedTerminationSignal = false
    private var terminationSource: DispatchSourceSignal?
    private var quitLimit: Timer?
{quit}
    @MainActor func shutdownNeonForCheck() {{
{hook}
    }}
    func installSignalSource() {{
{source}        source.resume()
    }}
}}
enum Relaunch {{
    static var helperReopens = false
{update}}}
""")
PY
{
    print 'import Foundation'
    /usr/bin/sed -n '/^struct ToolCommand:/,/^}$/p' Sources/Cala/CleanupSource.swift
} > "$out/ToolCommand.swift"
swiftc -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-quit" \
    "$out/QuitCode.swift" "$out/ToolCommand.swift" Sources/Cala/ToolProcess.swift Checks/Quit/main.swift
quits() { # mode, expected result: a hang prints "still running"
    local result=$("$out/cala-quit" "$1" "$out/$1.ready")
    [[ "$result" == "$2" ]] || { print -u2 "FAIL quit: $1: $result"; exit 1; }
}
quits neon-cleanup "neon-stopped"
print "PASS the extracted cleanup hook stops an in-flight Neon group synchronously"
quits save-stuck-quit "quit unsaved"
quits save-stuck-update "update unsaved"
quits save-stuck-signal "quit unsaved"
quits save-ends-update "update saved"
quits save-ends-signal "quit saved"
quits modal-signal "quit saved"
quits modal-loop-signal "quit saved"
print "PASS quitting waits for an account being saved, never without a limit"
quits neon-quit "quit saved neon-stopped"
quits save-stuck-neon-signal "quit unsaved neon-stopped"
print "PASS an in-flight Neon group is stopped synchronously during quit"
