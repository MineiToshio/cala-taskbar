# Setup (developers)

End users can use the download script or disk image: see the [README](../README.md). Release signing and notarization: [release.md](release.md).

## Requirements
- macOS 14 (Sonoma) or later to run Cala (`Package.swift` and `LSMinimumSystemVersion`); it is tested on macOS Tahoe, Apple silicon.
- To build: Xcode or the Command Line Tools with Swift 5.9 or later. There are no packages or third-party dependencies. `build.sh` makes a universal app (`arm64` and `x86_64`). If `/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk` exists it uses that SDK, because newer Command Line Tools lack the SwiftUI macro plugin (an `SDKROOT` you set wins).
- To install: `zsh`, `/usr/bin/ruby` and an administrator account (or an account that can write to `/Applications`).
- To run all the checks: Xcode as well, because `scripts/check-xctest.sh` runs `swift test` and XCTest does not come with the Command Line Tools.
- To ship a release (owner only): `python3`, the GitHub CLI (`gh`), Xcode, the update-signing key and the Google OAuth client file ([tasks.md](tasks.md)); see [Shipping](#shipping-a-change) and [release.md](release.md).

## Build and install
```bash
cd cala-taskbar          # wherever you cloned the repository
./install.sh             # build, install into /Applications and launch
```
Run `./install.sh` from your own account, never with `sudo` (it refuses to run as root). It builds and ad-hoc signs Cala with its fixed designated requirement, then stages the bundle with `ditto` in a private temporary folder on the same volume, checks it and swaps it in atomically (`renameatx_np`). It asks for `sudo` only when your account cannot replace the installed bundle by itself (it is not an administrator, `/Applications` is not writable, or an older copy has files you cannot modify). The new bundle belongs to the account that ran the installer, with group `admin`, group write permission, no write access for others and no inherited access controls. Only after publication does it stop Cala and the legacy LaunchAgents (`local.cala`, `local.mactaskbar`) in your session, and it waits up to 5 seconds for the old copy to quit. Then it opens `/Applications/Cala.app`, and only after that removes your per-user copies (`~/Applications/Cala.app` and `MacTaskbar.app`). If the old Cala does not quit or the new one does not open, the new bundle is already installed: the installer prints the `open /Applications/Cala.app` command and exits with an error (if it does not open and Cala had hidden the Dock, the installer first removes the long Dock delay so the Dock can be used).

`CALA_INSTALL_PREBUILT=/path/to/Cala.app ./install.sh` installs an already built bundle instead of building (this is how `scripts/ship.sh` installs the verified public release). It verifies the signature and the Keychain helper first and refuses to install an older version, or the same version with a build number that is not newer, over the installed one (an identical build is only relaunched).

`./build.sh` alone only produces `build/Cala.app` (or `$CALA_BUILD_DIR/Cala.app`), which is the build output, not the copy you should run. Never open `build/Cala.app` directly.

To relaunch without rebuilding, quit normally from Settings → Help and diagnostics → Advanced options → Quit Cala → **Quit…**, then reopen `/Applications/Cala.app`.
After a code change, run `./install.sh` again. The installer advances the build number above the installed build number, even for rebuilds from the same commit. If you set `CALA_BUILD_NUMBER` explicitly and keep the same version, use a higher build number so other sessions detect the update.

### Build variables
`build.sh` reads these from the environment:

| Variable | Default | Effect |
|---|---|---|
| `CALA_BUNDLE_ID` | `local.cala` | Bundle identifier (letters, digits, dots and hyphens). It names the preferences domain and the permission grants |
| `CALA_VERSION` | contents of `VERSION` | Marketing version `x.y.z` |
| `CALA_BUILD_NUMBER` | number of git commits | Integer build number. `install.sh` raises it above the installed build when you do not set it |
| `CALA_ARCHS` | `arm64 x86_64` | Architectures to build |
| `CALA_SIGN_IDENTITY` | `-` (ad hoc) | `codesign` identity, for example a Developer ID Application certificate |
| `CALA_BUILD_DIR` | `build` | Output folder |
| `CALA_SENTRY_DSN` | none | Enables sending problem reports (see below) |
| `CALA_GOOGLE_CLIENT_ID`, `CALA_GOOGLE_CLIENT_SECRET` | from `~/.config/cala/google-oauth-client.json` (or `CALA_GOOGLE_OAUTH_FILE`) | Google OAuth client for Tasks ([tasks.md](tasks.md)). Never committed; without it Tasks says it is unavailable |
| `CALA_QA_REGULAR` | none | `1` makes a normal (Dock) app so UI-automation tools can drive it. Testing only; `release.sh` refuses it |
| `CALA_UPDATE_TEST` | none | `1` compiles in the updater's fixture overrides (`CALA_UPDATE_*`); see [updates.md](updates.md). Never for a release |

### Checks
Every `scripts/check-*.sh` must pass before a change is installed. `./scripts/release.sh --checks-only` runs them all in parallel on a copy of the working tree and prints `PASS` or `FAIL` for each (`CALA_CHECKS_SERIAL=1` runs them one by one; compiled modules are cached in `CALA_MODULE_CACHE`, default `~/Library/Caches/cala/modules`). `check-xctest.sh` runs the XCTest suite with a temporary home folder, builds in `~/Library/Caches/cala/xctest` and leaves out two tests that measure speed.

## Shipping a change
This is what the repository's `AGENTS.md` asks of every change to the app, whoever makes it (docs-only changes need neither step):

1. The build and the checks pass.
2. Write `docs/releases/<version>.en.md` and `docs/releases/<version>.es.md` (short, in plain language, each under 8 KB) and commit them with the change.
3. Run `./scripts/ship.sh` from the repository root, on `main` with a clean working tree, and wait for it. It computes the next version (`patch` by default; also `minor`, `major` or an explicit `x.y.z`), makes the `Release x.y.z` commit and tag, builds a signed DMG and update feed, pushes, publishes the GitHub release, verifies the public feed and installs Cala from the verified public image with `install.sh`, which relaunches it. `--dry-run` only runs the checks and the notes check. Save the update-signing passphrase in the Keychain once with `./scripts/ship.sh --save-passphrase` (`--forget-passphrase` removes it); after that, shipping normally needs no password.
4. Report the version published and installed, or the step that failed. If installation fails after publishing, run `./scripts/ship.sh <version>` again.

Several sessions share `main`. Before you merge, commit or push to `main`, or start `ship.sh` or `install.sh`, run `pgrep -fl 'scripts/ship.sh|/install.sh'` and wait while anything runs: `ship.sh` owns `main` and may reset it to its release commit, leaving out whatever was merged meanwhile. Only the main session ships, installs or launches Cala, after merging parallel workers' changes. A second instance that is killed afterwards deletes the Dock autohide delay, so workers never open Cala.

## Installation security
**SECURITY.** Run `/Applications/Cala.app` from the shared `/Applications` directory. The bundle is owned by the account that installed it, has group `admin` with group write permission and no write access for others. Another user could replace a bundle through a writable parent such as `/Users/Shared` and inherit its Accessibility or Screen Recording grants. Use the installed copy for permissions and login.

**Re-grant after moving.** macOS ties Accessibility and Screen Recording grants to the app’s path and signature. In each account, add `/Applications/Cala.app` in System Settings → Privacy & Security and remove the entry for the previous path. If a grant looks on but fails, reset it and grant it again:
```bash
tccutil reset Accessibility local.cala
tccutil reset ScreenCapture local.cala
```

## Permissions (System Settings > Privacy & Security)
Cala works without any of them: each feature degrades on its own. The first launch shows a welcome that first offers to move Cala to Applications, then asks "What do you want to use?" (Bar, Zones or both) to activate those modules, then asks only for the permissions that choice needs, each with its reason and a button to the exact pane; status updates live (PermissionCenter, `Sources/Cala/Permissions.swift`). The Bar and the Switcher need Accessibility and Screen Recording; Zones alone needs only Accessibility. With the Bar chosen, the welcome also lists the optional permissions below, each asked the first time its feature is used. Settings → **Permissions** shows every grant and the module or feature that uses it. Module pages also offer buttons for missing access. Opening a Settings page leaves permission requests to explicit buttons. You can replay the welcome from **Help and diagnostics**.

| Permission | Used for | Pane |
|---|---|---|
| Accessibility | Listing, focusing, minimizing, closing, moving and resizing windows: Bar, Switcher (Option+Tab) and Zones | Privacy_Accessibility |
| Screen Recording | Window thumbnails for the Bar and the Switcher. Cala never records or sends your screen | Privacy_ScreenCapture |
| Calendar (full access) | Upcoming events in the clock panel and the Join button. Events stay on this Mac | Privacy_Calendars |
| Location | Wi-Fi network names, and the approximate location for Weather while its location mode is automatic | Privacy_LocationServices |
| Bluetooth | Listing and connecting paired devices from the tray | Privacy_Bluetooth |
| Automation (Finder) | Counting and emptying the Trash and restarting the Mac, only when you ask. Music asks for a separate grant the first time it controls YouTube Music in Chrome or Brave | Privacy_Automation |
| Notifications | Project failures and low or about-to-run-out Claude and Codex quotas | Cala's page in Notifications settings |

Cala never asks for Input Monitoring: `Permissions.swift` has no such grant, and the menu-tracking tap is deliberately mouse-only so it works without one.

To test the welcome from scratch:
```bash
pkill -u "$(id -u)" -x Cala
tccutil reset All local.cala                     # only Cala's grants
defaults delete local.cala                       # welcome state, login item choice, crash bookkeeping, other preferences
mv "$HOME/Library/Application Support/Cala" "$HOME/Library/Application Support/Cala.bak"
open /Applications/Cala.app
```

## Recommended system settings
1. **Hide the macOS Dock:** Settings → Taskbar → "Hide the macOS Dock". The app does it for you (see [features.md](features.md)); it keeps the Dock running because the bar reads badges from it. It sets auto-hide on with a 1000 s delay and turns on `no-bouncing` (otherwise an app asking for attention would open the hidden Dock), and restores your original values when you switch it off or, by default, quit. Manual alternative:
   ```bash
   defaults write com.apple.dock autohide -bool true && defaults write com.apple.dock autohide-delay -float 1000 && defaults write com.apple.dock no-bouncing -bool true && killall Dock
   ```
   A major macOS update may reset the setting; toggle the setting off/on or quit and start a fresh process to re-apply it. Reopening a running instance only opens Settings.
2. **Hide the menu bar:** Settings → Taskbar → macOS menu bar → "Hide the whole menu bar" (restored when turned off and, by default, on quit), or by hand in System Settings > Desktop & Dock > Menu Bar. Third-party menu bar icons cannot be moved into the taskbar (macOS does not allow it), so they only appear when the mouse goes to the top.
3. **If you used DockDoor**, you can remove the Homebrew cask with `brew uninstall --cask dockdoor`. Quit the running process first; deleting the app does not stop a copy already in memory. Other user sessions keep their own copy until they log out or the machine restarts.

The **Permissions** pane in the Settings window shows which grants are missing and opens the right page.

## Start at login
Settings → General → **Open at login** (and the last step of the welcome) saves your preference and registers Cala with `SMAppService.mainApp`. Cala migrates the old LaunchAgent (`~/Library/LaunchAgents/local.cala.plist`) and uses your saved preference or previous registration to re-register after a move. If macOS needs approval, Cala links to System Settings → General → Login Items. If registration fails, the preference stays saved and Settings offers **Retry**. In an account whose older copy left no preference or visible registration, turn on **Open at login** if you want it.

## Other user profiles
All accounts can run the same `/Applications/Cala.app`. The download script falls back to `~/Applications` for accounts that cannot write to `/Applications`; those copies update separately. Each account grants permissions once for that path and keeps its own login item, `config.json`, `zones.json` and preferences.

In each account that previously installed Cala under its home folder, quit the old instance, then run:

```bash
rm -rf "$HOME/Applications/Cala.app"
open /Applications/Cala.app
```

Once an account is running the shared copy with update detection, Cala checks for updates at launch, when the session becomes active, when the Mac wakes and about every five minutes. The copy on disk must have the same bundle ID and executable name and a runnable executable. Cala compares the version first and uses the build number to break ties. The same newer version and build must be detected at least five seconds apart. It defers while the session is inactive, a mouse button is held, zones mode is active, the Zones editor or welcome is open, Settings is visible or minimized, there is a modal window or sheet, the updater window is open, or an update is in progress. Cala then quits normally and opens the newer build in the same session. Updates installed from inside Cala itself (Settings → Help and diagnostics, `updateChecks` and `updateAutoInstall` in [configuration.md](configuration.md)) are described in [updates.md](updates.md).

**Fast user switching helper (optional).** To put the account you pick first on the login screen, Settings → Tray → User can install a small helper with an administrator password: `/Library/PrivilegedHelperTools/<bundle id>.login-focus` and `/Library/LaunchDaemons/<bundle id>.login-focus.plist`. It is shared by all accounts, can be updated or removed from the same setting, and `scripts/uninstall.sh` removes it with `sudo`.

## Crash and feedback reporting (optional)
To let a build send reports to your Sentry project, pass its DSN when building: `CALA_SENTRY_DSN='https://<key>@<host>/<project>' ./install.sh`. The DSN goes into the bundle's Info.plist (`CalaSentryDSN`) and is not stored in the repository. Without it the report window still opens but Send (Enviar) stays disabled.
