#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

core=Sources/Cala/StartupItemsCore.swift
scan=Sources/Cala/StartupItemsScan.swift
signing=Sources/Cala/StartupItemsSigning.swift
live=Sources/Cala/StartupItemsLive.swift
sampling=Sources/Cala/StartupItemsSampling.swift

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
guard_imports "$signing" 'Foundation|Darwin|Security'
guard_imports "$live" Foundation
guard_imports "$sampling" 'Foundation|Darwin'

service=Sources/Cala/StartupItemsService.swift
views=Sources/Cala/StartupItemsViews.swift
/usr/bin/python3 - "$core" "$scan" "$signing" "$live" "$sampling" "$service" "$views" <<'PYTHON'
import re
import sys
from pathlib import Path

# Keep tokens for string literals so an approved fixed destination cannot be substituted.
tokens = re.compile(r'/\*[\s\S]*?\*/|//[^\n]*|#?"(?:\\.|[^"\\])*"#?|[A-Za-z_]\w*|[^\s]')
approved = {
    "StartupItemsScan.swift": [
        'open("/" + components.joined(separator: "/"), O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)',
        'open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)',
        'openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)',
    ],
    "StartupItemsSigning.swift": [
        'open(resolved, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)',
    ],
    "StartupItemsSampling.swift": [
        'ToolProcess.live.run(ToolCommand(executable: "/bin/launchctl", arguments: ["list"], timeout: 1),'
        ' environment: [:], cwd: "/", isCancelled: { cancel.isCancelled })',
    ],
    "StartupItemsService.swift": [
        'NSWorkspace.shared.activateFileViewerSelecting([selection])',
        'Self.summaryFile.save(summary)',
        'StartupSummaryFile(directory: NSHomeDirectory() + "/Library/Application Support/Cala")',
    ],
}
summary_operations = [
    'func save(_ summary: StartupScanSummary)',
    'openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)',
    'unlinkat(parent, temporary, 0)',
    'write(descriptor, address.advanced(by: offset), bytes.count - offset)',
    'renameat(parent, temporary, parent, Self.name)',
]

def token_string(source):
    return ' ' + ' '.join(t for t in tokens.findall(source) if not t.startswith(('//', '/*'))) + ' '

def remove_operations(source, operations):
    for operation in operations:
        source = source.replace(token_string(operation), ' ', 1)
    return source

def forbidden(name, contents):
    # Evaluate all code outside the narrowly allowed summary implementation.
    source = token_string(contents)
    if name == "StartupItemsScan.swift":
        summary = token_string('struct StartupSummaryFile {')
        if summary in source:
            source, persistence = source.split(summary, 1)
            fixed_name = token_string('private static let name = "startup-last-scan.json"')
            staging_name = token_string('let temporary = "." + Self.name + "." + UUID().uuidString')
            if fixed_name in persistence and staging_name in persistence:
                persistence = remove_operations(persistence, summary_operations)
            source += persistence
    source = remove_operations(source, approved.get(name, []))
    # Remove literal tokens before looking for operation names and POSIX write flags.
    source = re.sub(r'#?"(?:\\.|[^"\\])*"#?', ' ', source)
    pattern = (r'\b(?:Process|NSTask|SMAppService|ToolProcess|launchctl|popen|posix_spawn\w*|exec[lv]\w*|'
               r'removeItem|trashItem|recycle|recycleURLs|moveItem|copyItem|createFile|replaceItemAt|'
               r'createDirectory|createSymbolicLink|forWriting|forUpdating|'
               r'write|writev|pwrite\w*|fwrite|fprintf|ftruncate|truncate|fopen|freopen|'
               r'creat|mkdir\w*|unlink\w*|rmdir|rename\w*|chmod\w*|chown\w*|'
               r'setxattr|removexattr|O_WRONLY|O_RDWR|O_CREAT|O_TRUNC|O_APPEND|'
               r'FileWrapper|UserDefaults|CFWriteStream\w*|openApplication|openFile|activateFileViewerSelecting)\b|'
               r'(?<!\. )\bsystem (?=\()|Darwin \. system\b|\. save\b|'
               r'\bStartupSummaryFile (?=\()|\bsymlink(?:at)? (?=\()|(?:\. |\b)open(?:at|_nocancel)? (?=\()|\. open\b')
    return re.search(pattern, source)

negatives = [
    ("StartupItemsSampling.swift", 'ToolProcess.live.run(ToolCommand(executable: "/bin/launchctl", arguments: ["bootout"], timeout: 1),'
                                  ' environment: [:], cwd: "/", isCancelled: { cancel.isCancelled })'),
    ("StartupItemsScan.swift", 'Darwin.open(path, O_RDONLY | O_CREAT)'),
    ("StartupItemsScan.swift", 'try payload.write(to: url)'),
    ("StartupItemsScan.swift", 'Darwin . write \n (fd, bytes, size)'),
    ("StartupItemsScan.swift", 'struct StartupSummaryFile { let name = "other.json"; ' + summary_operations[1] + ' }'),
    ("StartupItemsService.swift", 'NSWorkspace.shared.open(url) // consoleApp'),
    ("StartupItemsService.swift", 'NSWorkspace.shared.activateFileViewerSelecting([url])'),
    ("StartupItemsService.swift", 'Self.summaryFile.save(summary); Self.summaryFile.save(other)'),
    ("StartupItemsService.swift", 'StartupSummaryFile(directory: otherDirectory)'),
    ("StartupItemsService.swift", 'UserDefaults.standard.set(value, forKey: "startup-second-summary")'),
]
if not all(forbidden(name, sample) for name, sample in negatives):
    sys.exit("FAIL startup read-only guard accepted a negative fixture")
for argument in sys.argv[1:]:
    source = Path(argument)
    if not source.is_file():
        sys.exit(f"FAIL missing startup source: {source}")
    match = forbidden(source.name, source.read_text(encoding="utf-8"))
    if match:
        sys.exit(f"FAIL unexpected startup operation in {source}: {match.group()}")
PYTHON

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-startup" \
    "$core" "$scan" "$signing" "$live" Sources/Cala/{CalendarText,SystemRules,RestartRules,Formatting}.swift Checks/Startup/main.swift
signed_original="$out/cala-startup"
if [[ $(uname -m) == x86_64 ]]; then
    signed_original="$out/signed-original"
    cp "$out/cala-startup" "$signed_original"
    /usr/bin/codesign --force --sign - "$signed_original"
fi
args=(Checks/Startup/fixtures "$signed_original")

# Use codesign to select an independently verified Developer ID fixture.
# Trust evaluation can be unavailable in the sandbox even for installed apps.
for app in "/Applications/Google Chrome.app" "/Applications/Brave Browser.app" "/Applications/Slack.app" \
           "/Applications/Zoom Workplace.app" "/Applications/zoom.us.app"; do
    [[ -d $app ]] || continue
    [[ ! -L "$app" && ! -L "$app/Contents" && ! -L "$app/Contents/Info.plist" &&
        ! -L "$app/Contents/MacOS" ]] || continue
    executable=$(/usr/bin/plutil -extract CFBundleExecutable raw "$app/Contents/Info.plist" 2>/dev/null) || continue
    [[ -n $executable && $executable != */* && -f "$app/Contents/MacOS/$executable" ]] || continue
    app_executable="$app/Contents/MacOS/$executable"
    [[ ! -L "$app_executable" ]] || continue
    signing_info=$(/usr/bin/codesign --display --verbose=4 "$app_executable" 2>&1) || continue
    /usr/bin/grep -q '^Authority=Developer ID Application:' <<< "$signing_info" || continue
    team_id=$(/usr/bin/sed -n -E 's/^TeamIdentifier=([A-Z0-9]{10})$/\1/p' <<< "$signing_info")
    [[ -n $team_id ]] || continue
    if /usr/bin/codesign --verify --ignore-resources "$app_executable" >/dev/null 2>&1; then
        args+=("$app_executable" "$team_id")
        break
    fi
done
# Treat the Apple trust fixture as unavailable only when the system tool reports the same trust failure.
apple_reference_unavailable=0
if ! apple_reference=$(/usr/bin/codesign --verify --ignore-resources /bin/bash 2>&1) &&
   [[ $apple_reference == *CSSMERR_TP_NOT_TRUSTED* ]]; then
    apple_reference_unavailable=1
fi
TMPDIR="$out/" CALA_STARTUP_APPLE_FIXTURE_UNAVAILABLE=$apple_reference_unavailable "$out/cala-startup" "${args[@]}"
