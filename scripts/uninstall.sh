#!/bin/zsh
# Removes Cala from this Mac without opening it (the app also has Settings → Help and diagnostics → Advanced options → Uninstall Cala).
# Puts the Dock back if Cala had hidden it. Leaves permission entries in System Settings (listed at the end).
set -uo pipefail
ID=${CALA_BUNDLE_ID:-local.cala}
SUPPORT="$HOME/Library/Application Support"
[[ "$ID" =~ '^[A-Za-z0-9.-]+$' && "$ID" != "." && "$ID" != ".." && ${#ID} -le 220 ]] || { print -u2 'Invalid CALA_BUNDLE_ID'; exit 64; }
label="$ID.login-focus"
if [[ -e "/Library/LaunchDaemons/$label.plist" || -L "/Library/LaunchDaemons/$label.plist" ||
      -e "/Library/PrivilegedHelperTools/$label" || -L "/Library/PrivilegedHelperTools/$label" ]]; then
  admin_script_path="${0:A:h}/../packaging/login-focus-admin.sh"
  as_admin=()
  (( EUID == 0 )) || as_admin=(/usr/bin/sudo)
  if [[ -f "$admin_script_path" ]]; then
    admin_script=$(/bin/cat "$admin_script_path") || exit 1
    "${as_admin[@]}" /bin/zsh -f -c "$admin_script" cala-login-focus remove "$ID"
  elif ! "${as_admin[@]}" /bin/launchctl bootout "system/$label" 2>/dev/null &&
       /bin/launchctl print "system/$label" >/dev/null 2>&1; then
    false
  else
    "${as_admin[@]}" /bin/rm -f "/Library/PrivilegedHelperTools/$label" "/Library/LaunchDaemons/$label.plist"
  fi || {
    print -u2 'No se pudo quitar el ayudante de Cala. / Could not remove the Cala helper.'
    exit 1
  }
fi

pkill -x Cala 2>/dev/null; sleep 1
# Stop the crash watchdog from reopening it, then make sure it is gone.
touch "$SUPPORT/Cala/no-relaunch" 2>/dev/null
pkill -f "$SUPPORT/Cala/watchdog.sh" 2>/dev/null
pkill -9 -x Cala 2>/dev/null

# Dock and menu bar: put back what Cala saved before hiding them (its config.json keeps the originals).
CONFIG="$SUPPORT/Cala/config.json"
get() { /usr/bin/plutil -extract "$1" raw -o - "$CONFIG" 2>/dev/null; }
restart_dock=0
# no-bouncing (so the hidden Dock never opened for an app asking for attention): back only if Cala's value is still there.
if [[ -f "$CONFIG" && "$(get dockBackupNoBouncingSaved)" == "true" && "$(defaults read com.apple.dock no-bouncing 2>/dev/null)" == "1" ]]; then
  if [[ -n "$(get dockBackupNoBouncing)" ]]; then defaults write com.apple.dock no-bouncing -bool "$(get dockBackupNoBouncing)"; else defaults delete com.apple.dock no-bouncing 2>/dev/null; fi
  restart_dock=1
fi
if [[ -f "$CONFIG" && "$(get dockBackupSaved)" == "true" ]]; then
  dock_autohide=$(defaults read com.apple.dock autohide 2>/dev/null)
  dock_delay=$(defaults read com.apple.dock autohide-delay 2>/dev/null)
  dock_pending=$(get dockOverridePending)
  if [[ "$dock_delay" =~ '^[0-9]+([.][0-9]+)?$' ]] &&
     { [[ "$dock_pending" != "false" ]] && (( dock_delay == 1000 )) ||
       [[ "$dock_pending" == "false" && "$dock_autohide" == "1" ]] && (( dock_delay >= 100 )); }; then
    if [[ "$dock_autohide" == "1" ]]; then
      if [[ -n "$(get dockBackupAutohide)" ]]; then defaults write com.apple.dock autohide -bool "$(get dockBackupAutohide)"; else defaults delete com.apple.dock autohide 2>/dev/null; fi
    fi
    if [[ -n "$(get dockBackupDelay)" ]]; then defaults write com.apple.dock autohide-delay -float "$(get dockBackupDelay)"; else defaults delete com.apple.dock autohide-delay 2>/dev/null; fi
    restart_dock=1
    echo "Dock restaurado"
  fi
fi
# The Dock only picks these up (and bouncing only comes back) after a restart: once, after every write.
(( restart_dock )) && killall Dock 2>/dev/null
if [[ -f "$CONFIG" && "$(get hideMenuBar)" == "true" ]]; then
  echo "Cala tenía oculta la barra de menús: vuelve a mostrarla en Ajustes del Sistema → Centro de control → Ocultar automáticamente la barra de menús."
fi

for agent in "$HOME/Library/LaunchAgents/local.cala.plist" "$HOME/Library/LaunchAgents/local.mactaskbar.plist"; do
  [[ -f "$agent" ]] && { launchctl bootout "gui/$(id -u)" "$agent" 2>/dev/null; rm -f "$agent"; }
done
for f in "$SUPPORT/Cala" "$SUPPORT/MacTaskbar"; do
  backups="$f/Worktree Backups"
  if [[ ! -L "$f" && -d "$backups" ]] &&
     { [[ -L "$backups" ]] || ! contents=$(/usr/bin/find "$backups" -mindepth 1 -maxdepth 1 -print -quit) || [[ -n "$contents" ]]; }; then
    /usr/bin/find "$f" -mindepth 1 -maxdepth 1 ! -name 'Worktree Backups' -exec /bin/rm -rf -- {} +
    echo "Se conservaron las copias de worktrees en: $backups"
  else
    /bin/rm -rf -- "$f"
  fi
done
defaults delete "$ID" 2>/dev/null
rm -rf "$HOME/Library/Caches/$ID" "$HOME/Library/HTTPStorages/$ID" "$HOME/Library/HTTPStorages/$ID.binarycookies" \
       "$HOME/Library/WebKit/$ID" "$HOME/Library/Saved Application State/$ID.savedState"
failed=0
for app in /Applications/Cala.app "$HOME/Applications/Cala.app"; do
  [[ -d "$app" ]] || continue
  dest="$HOME/.Trash/Cala.app"
  if [[ -e "$dest" || -L "$dest" ]]; then
    stamp=$(date +%Y%m%d-%H%M%S)
    dest="$HOME/.Trash/Cala $stamp.app"
    n=1
    while [[ -e "$dest" || -L "$dest" ]]; do
      dest="$HOME/.Trash/Cala $stamp-$n.app"
      (( n += 1 ))
    done
  fi
  if mv "$app" "$dest"; then
    echo "Movida a la Papelera: $app"
  else
    failed=1
  fi
done
(( failed == 0 )) || exit 1
echo "Cala desinstalada. Para quitar también sus permisos:"
echo "  tccutil reset All $ID"
echo "Las contraseñas y accesos que guardaste siguen en el Llavero: búscalos como “Cala” en Acceso a Llaveros. / Passwords and sign-ins you saved stay in the Keychain: search for “Cala” in Keychain Access."
