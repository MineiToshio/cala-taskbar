# Reverting to the normal Dock

**Shortest way:** Settings → Help and diagnostics → Advanced options → **Uninstall Cala → Uninstall…** restores the saved Dock and menu bar (and the menu bar icons Cala moved), removes the current account’s login item and stops the crash watchdog, cleans up Cala’s Claude statusLine entry, deletes the passwords and sign-ins saved for Mail, Google Tasks, Vercel and Sentry, deletes Cala’s settings, logs and caches and tries to move the app to the Trash. If the optional login-focus helper is installed in `/Library` (Settings → Tray → User), it is removed first, with an administrator prompt; if that fails you can cancel or uninstall anyway. If Claude statusLine cleanup, restoring the Dock or removing the login item fails, the uninstaller stops and lets you retry; if the Dock or the login item fails again, you can uninstall anyway. The shared bundle is used by all accounts. The standalone `scripts/uninstall.sh` removes the login-focus helper too (it asks for `sudo` if the helper is there), handles local files and legacy LaunchAgents, attempts to move the installed copies to the Trash, and prints manual menu bar instructions. It cannot delete the saved passwords and sign-ins; search for “Cala” in Keychain Access. For the current login item and statusLine, use the controls below before running that script.

For manual removal, turn off **Open at login** in Settings → General and disable the Claude statusLine in Settings → Integrations → Claude & Codex before quitting. Removing the shared bundle affects every account.

## 1. Stop the taskbar
Settings → Help and diagnostics → Advanced options → Quit Cala → **Quit…** (there is no Quit in the bar's right-click menu; the Cala icon in the menu bar has **Quit Cala** when the Bar is off, or when it is on and Settings → Zones → “Show the icon in the menu bar” is enabled with Zones on). To open it again: Spotlight or Launchpad, search "Cala", or `open /Applications/Cala.app`.

## 2. Remove start at login
If you skipped the login setting before quitting, disable Cala under System Settings → General → Login Items. Then remove the shared app with the bar quit:
```bash
sudo rm -rf /Applications/Cala.app
```

For a per-user installation, remove `~/Applications/Cala.app` instead.

## 3. Bring the Dock back
**Easiest:** Settings → Taskbar → switch off "Hide the macOS Dock" (before quitting). It restores the exact previous values.

By hand:

**Original behavior (auto-hide, shows instantly on hover):** remove the 1000 s delay. System Settings has no control for this, it needs the command:
```bash
defaults delete com.apple.dock autohide-delay && killall Dock
```

**Always-visible Dock:** System Settings > Desktop & Dock > turn off "Automatically hide and show the Dock".

While it hides the Dock, Cala also sets `no-bouncing`, so an app asking for attention does not open it. If you never set that yourself, remove it too:
```bash
defaults delete com.apple.dock no-bouncing && killall Dock
```

## 4. Menu bar
System Settings > Desktop & Dock > Menu Bar > "Automatically hide and show" = Never (on some macOS versions the switch is under Control Center, as `scripts/uninstall.sh` prints).

## 5. Optional cleanup
Both uninstallers keep a nonempty `Worktree Backups` folder in Application Support. Move it somewhere safe before manually deleting the folder below if you still need those backups.

```bash
rm -rf "$HOME/Library/Application Support/Cala"      # config and debug log
tccutil reset All local.cala                            # every permission Cala was given
defaults delete local.cala                              # remaining preferences, such as update state
rm -rf "$HOME/Library/Caches/local.cala" "$HOME/Library/HTTPStorages/local.cala" \
  "$HOME/Library/HTTPStorages/local.cala.binarycookies" "$HOME/Library/WebKit/local.cala" \
  "$HOME/Library/Saved Application State/local.cala.savedState"   # caches and web sign-ins
```
Passwords and sign-ins saved for Mail, Google Tasks, Vercel and Sentry stay in the Keychain after a manual removal: search for “Cala” in Keychain Access and delete them.

If you enabled the Claude Code statusLine (Settings → Integrations → Claude & Codex), switch it off first: that removes only Cala's entry. The first backup of your Claude `settings.json` stays next to it as `settings.json.mactaskbar.bak`; delete it and `claude-statusline.sh` / `claude-usage.json` (inside the Application Support folder above) if you no longer want them.
The project folder (including `build/Cala.app`) can then be deleted.

## DockDoor
If you previously removed DockDoor through Homebrew, install it again with `brew install --cask dockdoor`.

## What the Dock switch does
Settings → Taskbar → **Hide the macOS Dock** turns on Dock auto-hide with a very long delay, sets `no-bouncing` and restarts the Dock. Turning it off restores the exact previous values, kept in `config.json` (`dockBackup*`). If "Restore the Dock when quitting Cala" is on (default), quitting the bar also restores the Dock, and launching it again hides it again.

Normal Quit and SIGTERM run the Dock restore handler when that setting is enabled. A crash, force-quit or SIGKILL cannot run cleanup. With **Reopen Cala if it quits on its own** on, Cala comes back and manages the Dock again; if it stays closed and the Dock stays hidden, use the manual commands above.
