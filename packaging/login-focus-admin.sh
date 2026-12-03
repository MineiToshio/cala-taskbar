#!/bin/zsh -f
# The running app supplies this script and the helper digest from its signed executable.
emulate sh
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077
action=${1-}
id=${2-}
case "$id" in ''|*[!A-Za-z0-9.-]*) exit 64 ;; esac
[ "${#id}" -le 220 ] && [ "$(/usr/bin/id -u)" = 0 ] || exit 64
case "$action:$#" in install:4|remove:2) ;; *) exit 64 ;; esac
label=$id.login-focus
tools=/Library/PrivilegedHelperTools
daemons=/Library/LaunchDaemons
program=$tools/$label
plist=$daemons/$label.plist
job=system/$label

protected_dir() {
    [ -d "$1" ] && [ ! -L "$1" ] && [ "$(/usr/bin/stat -f '%u:%g' "$1")" = 0:0 ] || exit 73
    mode=$(/usr/bin/stat -f '%Lp' "$1")
    [ "$((0$mode & 022))" -eq 0 ] || exit 73
}
protected_dir /Library
protected_dir "$daemons"

acquire_lock() {
    lock=$1/.cala-login-focus.lock
    [ ! -L "$lock" ] || return 73
    if [ ! -e "$lock" ]; then (set -C; : > "$lock") 2>/dev/null || true; fi
    [ -f "$lock" ] && [ ! -L "$lock" ] && [ "$(/usr/bin/stat -f '%u:%Lp' "$lock")" = "$(/usr/bin/id -u):600" ] || return 73
    # Keep a stable inode. The kernel releases the lock even if the installer is killed.
    zmodload zsh/system
    zsystem flock -t 10 "$lock" || return 75
}
acquire_lock "$daemons"
if [ -e "$tools" ] || [ -L "$tools" ]; then
    protected_dir "$tools"
elif [ "$action" = install ]; then
    /usr/bin/install -d -o root -g wheel -m 0755 "$tools"
fi
for file in "$program" "$plist"; do
    if [ -e "$file" ] || [ -L "$file" ]; then
        [ -f "$file" ] && [ ! -L "$file" ] && [ "$(/usr/bin/stat -f '%u:%g' "$file")" = 0:0 ] || exit 73
    fi
done

was_loaded=false
if /bin/launchctl print "$job" >/dev/null 2>&1; then was_loaded=true; fi
stop_job() {
    if "$was_loaded"; then /bin/launchctl bootout "$job"; fi
}
if [ "$action" = remove ]; then
    stop_job
    /bin/rm -f "$plist" "$program"
    exit
fi
app=$3
digest=$4
case "$app" in /*.app) ;; *) exit 64 ;; esac
case "$digest" in *[!0-9a-f]*) exit 64 ;; esac
[ "${#digest}" -eq 64 ] || exit 64
source=$app/Contents/Helpers/cala-login-focus
[ -f "$source" ] && [ "$(/bin/realpath "$source")" = "$source" ] || exit 66

stage=$(/usr/bin/mktemp -d "$tools/.$label.XXXXXXXX")
restore=false
cleanup() {
    result=$?
    trap - EXIT HUP INT TERM
    if "$restore"; then
        if /bin/launchctl print "$job" >/dev/null 2>&1; then /bin/launchctl bootout "$job" || exit 74; fi
        /bin/rm -f "$program" "$plist" || exit 74
        if [ -f "$stage/old-helper" ]; then /bin/mv -f "$stage/old-helper" "$program" || exit 74; fi
        if [ -f "$stage/old-plist" ]; then /bin/mv -f "$stage/old-plist" "$plist" || exit 74; fi
        if "$was_loaded" && [ -f "$plist" ]; then /bin/launchctl bootstrap system "$plist" || exit 74; fi
    fi
    /bin/rm -rf "$stage"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
# Copy symlinks as links only; accept just a regular file with exactly the embedded digest.
/bin/cp -RPX "$source" "$stage/source"
[ -f "$stage/source" ] && [ ! -L "$stage/source" ] || exit 66
/usr/bin/xattr -c "$stage/source"
sum=$(/usr/bin/shasum -a 256 < "$stage/source")
[ "${sum%% *}" = "$digest" ] || exit 65
/usr/bin/install -o root -g wheel -m 0755 "$stage/source" "$stage/helper"
/usr/bin/codesign --verify --all-architectures --strict "$stage/helper"
/bin/cat > "$stage/input.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>Program</key><string>$program</string>
<key>ProgramArguments</key><array><string>$program</string><string>$label</string></array>
<key>MachServices</key><dict><key>$label</key><true/></dict>
<key>AssociatedBundleIdentifiers</key><string>$id</string>
</dict></plist>
PLIST
/usr/bin/plutil -lint -s "$stage/input.plist"
/usr/bin/install -o root -g wheel -m 0644 "$stage/input.plist" "$stage/daemon.plist"
if [ -f "$program" ]; then /bin/ln "$program" "$stage/old-helper"; fi
if [ -f "$plist" ]; then /bin/ln "$plist" "$stage/old-plist"; fi
stop_job
restore=true
/bin/mv -f "$stage/helper" "$program"
/bin/mv -f "$stage/daemon.plist" "$plist"
/bin/launchctl bootstrap system "$plist"
restore=false
