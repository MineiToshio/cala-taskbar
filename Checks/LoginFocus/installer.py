from pathlib import Path
import plistlib
import re
import select
import subprocess
import sys


directory = Path(sys.argv[1])
script = Path("packaging/login-focus-admin.sh").read_text()
lock_function = re.search(r"^acquire_lock\(\) \{\n.*?^\}", script, re.MULTILINE | re.DOTALL)[0]
lock_command = "\n".join((
    "emulate sh", "set -eu", "umask 077", lock_function, 'acquire_lock "$1"',
    "printf 'locked\\n'", 'if [ "${2-}" = hold ]; then read -r release; fi',
))
lock_args = ["/bin/zsh", "-f", "-c", lock_command, "test-lock", str(directory)]


def start_lock(*args):
    return subprocess.Popen([*lock_args, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)


def wait_for_lock(process):
    assert select.select([process.stdout], [], [], 5)[0], "process did not acquire the lock"
    assert process.stdout.readline() == "locked\n", "process exited without acquiring the lock"


with start_lock("hold") as first, start_lock("hold") as second:
    # Either process may win the first acquisition. The other must wait.
    ready, _, _ = select.select([first.stdout, second.stdout], [], [], 5)
    assert len(ready) == 1, "exactly one instance must acquire the lock"
    owner, waiter = (first, second) if ready[0] is first.stdout else (second, first)
    wait_for_lock(owner)
    assert not select.select([waiter.stdout], [], [], 0.2)[0], "second instance entered while lock was held"
    owner.communicate(input="release\n", timeout=5)
    assert owner.returncode == 0
    wait_for_lock(waiter)
    waiter.communicate(input="release\n", timeout=5)
    assert waiter.returncode == 0
print("PASS portable lock serializes two instances")

with start_lock("hold") as owner:
    wait_for_lock(owner)
    owner.kill()
    owner.wait(timeout=5)
lock_file = directory / ".cala-login-focus.lock"
inode = lock_file.stat().st_ino
result = subprocess.run(lock_args, check=True, capture_output=True, text=True, timeout=5)
assert result.stdout == "locked\n" and lock_file.stat().st_ino == inode
print("PASS portable lock recovers after an orphaned owner")

template = script.split("<<PLIST\n", 1)[1].split("\nPLIST\n", 1)[0]
render = 'id=$1\nlabel=$id.login-focus\nprogram=/Library/PrivilegedHelperTools/$label\ncat <<PLIST\n' + template + "\nPLIST\n"
bundle_id = "com.example.cala"
output = subprocess.check_output(["/bin/sh", "-c", render, "test-plist", bundle_id])
plist = plistlib.loads(output)
assert plist["AssociatedBundleIdentifiers"] == bundle_id
assert plist["Label"] == bundle_id + ".login-focus"
print("PASS generated plist associates the daemon with the bundle identifier")
