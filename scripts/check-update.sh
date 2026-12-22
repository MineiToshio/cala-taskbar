#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

src=Sources/Cala
policy=$src/UpdatePolicy.swift
core=("$src"/Update{Version,Feed,Rules,Signature}.swift)
installer=$src/UpdateInstaller.swift
python3 - "$policy" "${core[@]}" "$installer" <<'PY'
import re, sys
from pathlib import Path
for name in sys.argv[1:]:
    path = Path(name)
    allowed = {"Foundation"}
    if path.stem == "UpdateSignature":
        allowed.add("CryptoKit")
    if path.stem == "UpdateInstaller":
        allowed.update(["Darwin", "Security"])
    source = path.read_text()
    for module in re.findall(r"^\s*(?:@\w+\s+|(?:public|internal|private)\s+)*import\s+(\w+)", source, re.M):
        if module not in allowed:
            sys.exit(f"FAIL {name}: import {module}")
PY
if /usr/bin/grep -nE '/usr/bin/lipo|xcrun|PlistBuddy' "${core[@]}" "$installer" "$policy"; then
    print -u2 "FAIL updater uses a development tool"
    exit 1
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
python3 -E - "$out" <<'PY'
import base64
import json
import os
import plistlib
import subprocess
import sys
from pathlib import Path

fixture = Path(sys.argv[1]).resolve()
(fixture / "home").mkdir()
for name, body in {
    "curl": """#!/bin/bash
url="${@: -1}"
if [[ "$url" == https://api.github.com/repos/MineiToshio/cala-taskbar/releases/latest ]]; then
  cat "$CALA_ASSET_FIXTURE/release.json"
else
  printf '%s\n' "$url" >> "$CALA_ASSET_FIXTURE/downloads"
  while (( $# >= 2 )); do
    if [[ "$1" == -o ]]; then
      printf 'stub download\n' > "$2"
      exit
    fi
    shift
  done
  exit 1
fi
""",
    "hdiutil": "#!/bin/bash\nexit 1\n",
}.items():
    stub = fixture / name
    stub.write_text(body)
    stub.chmod(0o700)

env = {**os.environ, "PATH": f"{fixture}:{os.environ['PATH']}", "CALA_ASSET_FIXTURE": str(fixture),
       "HOME": str(fixture / "home"), "TMPDIR": str(fixture)}
for name in ("CALA_DMG_URL", "CALA_SHA_URL"):
    env.pop(name, None)

base = "https://github.com/MineiToshio/cala-taskbar/releases/download/v1.2.3/"
versioned = ["Cala-1.2.3.dmg", "Cala-1.2.3.dmg.sha256"]
downloads = fixture / "downloads"
installer = Path("scripts/get-cala.sh").read_text()
download = installer[:installer.index('\nmkdir -p "$mnt"')]
for assets, expected, message in [
    (["Cala.dmg", "Cala-9.8.7.dmg.sha256", "latest.json", *versioned], versioned,
     "does not match its published checksum"),
    (["latest.json", *versioned], versioned, "does not match its published checksum"),
    (["Cala.dmg", versioned[0], "Cala-9.8.7.dmg.sha256"], [],
     "no versioned disk image and matching checksum"),
]:
    downloads.write_text("")
    (fixture / "release.json").write_text(json.dumps({
        "tag_name": "v1.2.3",
        "assets": [{"browser_download_url": base + name} for name in assets],
    }))
    result = subprocess.run(["/bin/bash", "-c", download], env=env, capture_output=True, text=True)
    assert result.returncode == 1 and message in result.stderr, (result.stdout, result.stderr)
    assert downloads.read_text().splitlines() == [base + name for name in expected], assets
print("PASS installer selects the versioned DMG and its matching checksum")

start = installer.index("tmp=$(mktemp -d)")
cleanup = installer[start:installer.index('say "› Downloading', start)]
publish_app = installer[installer.index('dest="$dest_dir/Cala.app"'):]
installer_fixture = r'''
set -euo pipefail
BUNDLE_ID=local.cala
say() { :; }
fail() { echo "$*" >&2; exit 1; }
hdiutil() { :; }
xattr() { :; }
ditto() {
  mkdir -p "$2"
  if [[ "$TEST_MODE" == copy ]]; then
    touch "$2/partial"
    return 1
  fi
  /bin/cp -R "$1"/. "$2"
}
codesign() {
  [[ "$1 $2 $3" == "--verify --deep --strict" && -f "$4/Contents/Info.plist" && "$TEST_MODE" != verify ]]
}
pgrep() { [[ ! -f "$HOME/quit" ]]; }
pkill() { touch "$HOME/quit"; }
open() { touch "$HOME/open"; }
mv() {
  if [[ "$TEST_MODE" == swap && "$1" == */.cala-install.*/Cala.app ]]; then return 1; fi
  /bin/mv "$@"
}
'''
for mode in ("copy", "verify", "swap", "unrelated", "success", "fresh"):
    home = fixture / f"install-{mode}"
    dest_dir = home / "Applications"
    dest = dest_dir / "Cala.app"
    image = home / "image"
    new = image / "Cala.app"
    assert all(path != fixture and path.is_relative_to(fixture) for path in [home, dest, new])
    dest_dir.mkdir(parents=True)
    for bundle, version, identifier in [(new, "2.0.0", "local.cala"), (dest, "1.0.0", "other.app" if mode == "unrelated" else "local.cala")]:
        if bundle == dest and mode == "fresh":
            continue
        (bundle / "Contents").mkdir(parents=True)
        (bundle / "Contents/Info.plist").write_bytes(
            plistlib.dumps({"CFBundleIdentifier": identifier, "CFBundleShortVersionString": version}))
    command = installer_fixture + cleanup + '\nmnt="$FIXTURE_IMAGE"\ndest_dir="$HOME/Applications"\n' + publish_app
    result = subprocess.run(["/bin/bash", "-c", command],
                            env={**env, "HOME": str(home), "FIXTURE_IMAGE": str(image), "TEST_MODE": mode},
                            capture_output=True, text=True)
    installed = mode in ("success", "fresh")
    assert result.returncode == int(not installed), (mode, result.returncode, result.stdout, result.stderr)
    assert (home / "quit").exists() == (installed or mode == "swap"), mode
    assert (home / "open").exists() == installed, mode
    assert not list(dest_dir.glob(".cala-install.*")), mode
    plist = plistlib.loads((dest / "Contents/Info.plist").read_bytes())
    assert plist["CFBundleShortVersionString"] == ("2.0.0" if installed else "1.0.0"), mode
print("PASS installer stages and verifies bundles before replacement, with rollback on failure")

notarize = Path("scripts/notarize.sh").read_text().split("\nauth=()\n", 1)[1]
notary_fixture = r'''
set -euo pipefail
file=$1
xcrun() {
  print -r -- "$1 $2" >> "$NOTARY_CALLS"
  if [[ "$1 $2" == "notarytool submit" ]]; then
    print -r -- "{\"status\":\"$NOTARY_RESULT\",\"id\":\"fixture-id\"}"
  fi
}
auth=()
'''
notary_file = fixture / "fixture.dmg"
notary_file.touch()
notary_calls = fixture / "notary-calls"
notary_env = {key: value for key, value in env.items()
              if not key.startswith(("CALA_NOTARY_", "CALA_APPLE_", "CALA_TEAM_", "CALA_APP_PASSWORD"))}
for verdict, code, calls in [("Accepted", 0, ["notarytool submit", "stapler staple", "stapler validate"]),
                             ("Invalid", 1, ["notarytool submit"]), ("legacy", 2, [])]:
    notary_calls.write_text("")
    credentials = ({"CALA_APPLE_ID": "fixture", "CALA_TEAM_ID": "fixture", "CALA_APP_PASSWORD": "fixture"}
                   if verdict == "legacy" else {"CALA_NOTARY_PROFILE": "fixture"})
    result = subprocess.run(["/bin/zsh", "-f", "-c", notary_fixture + notarize, "notarize", str(notary_file)],
                            env={**notary_env, **credentials, "NOTARY_RESULT": verdict, "NOTARY_CALLS": str(notary_calls)},
                            capture_output=True, text=True)
    assert result.returncode == code and notary_calls.read_text().splitlines() == calls, (verdict, result.stderr)
    if verdict == "Invalid":
        assert "fixture-id" in result.stderr
    if verdict == "legacy":
        assert "notarytool store-credentials" in result.stderr
print("PASS notarization staples accepted submissions and requires supported credentials")

# Resume with a saved feed, using only the publishing block and local command stubs.
draft = fixture / "draft"
draft.mkdir()
ship = Path("scripts/ship.sh").read_text()
start = ship.index("verify_draft() {")
verifier = ship[start:ship.index("prepare_tag() {", start)]
start = ship.index('if [[ "$release_state" != published ]]; then')
publish = ship[start:ship.index("verify_public() {", start)]
harness = r'''
set -euo pipefail
fixture=$1
work=$fixture
release_state=draft
tag=v1.2.3
repo=fixture
asset=build/Cala-1.2.3.dmg
pending_feed="$fixture/pending.json"
release_head=fixture
gh_cli=mock_gh
signer=mock_signer
fail() { print -u2 -r -- "$1 / $2"; exit 1; }
push_release_refs() { return 0; }
require_clean_head() { return 0; }
mock_signer() { cmp -s "$5" "$pending_feed"; }
mock_gh() {
  case "$1 $2" in
    'release view') cat "$fixture/assets.json" ;;
    'release download') cp "$fixture/$7" "$9" ;;
    'release edit') touch "$fixture/published" ;;
    *) return 1 ;;
  esac
}
'''
name, checksum = versioned
digest = "a" * 64
manifest = json.dumps({"dmg": {"size": 512, "sha256": digest}}).encode()
feed = json.dumps({"manifest": base64.b64encode(manifest).decode(), "signature": "fixture"})
(draft / "pending.json").write_text(feed)
(draft / "latest.json").write_text(feed)
valid_dmg = {"name": name, "state": "uploaded", "size": 512, "digest": "sha256:" + digest}
alias = {**valid_dmg, "name": "Cala.dmg"}
checksum_asset = {"name": checksum, "state": "uploaded"}
valid_checksum = f"{digest}  {name}\n"
for case, assets, checksum_text in [
    ("valid", [valid_dmg, alias, checksum_asset], valid_checksum),
    ("stale alias", [valid_dmg, {**alias, "digest": "sha256:" + "b" * 64}, checksum_asset], valid_checksum),
    ("missing versioned DMG", [alias, checksum_asset], valid_checksum),
    ("incomplete DMG", [valid_dmg, {**alias, "state": "starter"}, checksum_asset], valid_checksum),
    ("wrong DMG size", [{**valid_dmg, "size": 513}, alias, checksum_asset], valid_checksum),
    ("missing checksum", [valid_dmg, alias], None),
    ("wrong checksum", [valid_dmg, alias, checksum_asset], f"{'b' * 64}  {name}\n"),
]:
    (draft / "assets.json").write_text(json.dumps({"assets": assets}))
    (draft / "published").unlink(missing_ok=True)
    if checksum_text is None:
        (draft / checksum).unlink(missing_ok=True)
    else:
        (draft / checksum).write_text(checksum_text)
    result = subprocess.run(
        ["/bin/zsh", "-c", harness + verifier + publish, "check-update", str(draft)],
        cwd=draft, capture_output=True, text=True,
    )
    valid = case == "valid"
    assert (draft / "published").exists() == valid, case
    assert result.returncode == (0 if valid else 1), (case, result.stdout, result.stderr)
    if not valid:
        assert "Sigue como borrador. / Draft" in result.stderr and "It is still a draft." in result.stderr, case
print("PASS resumed publishing refuses incomplete or mismatched draft assets")
PY

python3 - <<'PY'
import re, subprocess
from collections import defaultdict
from pathlib import Path

matches = subprocess.check_output([
    "/usr/bin/grep", "-RnE", "--include=*.swift",
    r"UpdateTestHook|updateTestHook|local\.cala\.test\.update|update-test-state\.json", "Sources",
], text=True)
references = defaultdict(set)
for match in matches.splitlines():
    file, line, _ = match.split(":", 2)
    references[Path(file)].add(int(line))

hook = Path("Sources/Cala/UpdateTestHook.swift")
for path in references.keys() | {hook}:
    branches = []
    for number, line in enumerate(path.read_text().splitlines(), 1):
        directive = re.fullmatch(r"\s*#(if|elseif|else|endif)\b\s*(.*?)\s*(?://.*)?", line)
        if directive:
            kind, condition = directive.groups()
            if kind == "if":
                branches.append(condition == "CALA_UPDATE_TEST")
            elif kind == "endif":
                branches.pop()
            else:
                branches[-1] = False
        elif (number in references[path] or (path == hook and line.strip())) and not any(branches):
            raise SystemExit(f"FAIL {path}:{number}: updater test hook outside #if CALA_UPDATE_TEST")
print("PASS updater test hook is conditionally compiled")
PY
compile=(swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}")
"${compile[@]}" -o "$out/cala-update" "$policy" "$src/UpdateVersion.swift" Checks/Update/main.swift
"$out/cala-update"
"${compile[@]}" -o "$out/core" "${core[@]}" Checks/UpdateCore/main.swift
"$out/core"
"${compile[@]}" -D CALA_UPDATE_TEST -o "$out/install" "${core[@]}" "$installer" "$src/AppPaths.swift" "$src/Watchdog.swift" Checks/UpdateInstall/main.swift
"${compile[@]}" -D CALA_UPDATE_TEST -o "$out/fixture-helper" Sources/CalaUpdateHelper/main.swift
codesign --force --sign - --identifier local.cala.update "$out/fixture-helper"
"$out/install" "$out/fixtures" "$out/fixture-helper"
