# In-app updates: design (v1)

Status: implemented and shipping. Release and multi-account acceptance are covered by the fixture ladder below. Code references name files and symbols, not line numbers, because lines drift.
- The repository is public.
- The installed bundle belongs to the user (group `admin`, group-writable). Cala never asks for elevated privileges.
- The release key is an encrypted file on the maintainer's Mac.
- Cala checks for updates by default. Installing on its own is off by default.

The design below was red-teamed. Each finding is answered where it applies, with a code reference.

Goal: about once a day Cala checks GitHub for a newer release and shows its version and notes. One click downloads it, verifies it, replaces `/Applications/Cala.app` and relaunches. No browser and no password are involved. A discreet indicator leads straight to the install. Nothing is touched until the download has passed verification. The rollback helper restores the previous Cala if the new build fails its launch check. Section 6 describes the reboot window and manual replacement behavior.

## 1. Why a custom updater, not Sparkle 2

Sparkle would have to be embedded by hand in the bundle that `build.sh` assembles. That means a framework, XPC services and `Autoupdate`, each re-signed inside-out ([docs](https://www.sparkle-project.org/documentation/sandboxing)). With ad-hoc signing and the hardened runtime, library validation can refuse the framework ([docs](https://sparkle-project.org/documentation/)), which would force `disable-library-validation` on every build. Its UI would bypass `tx()`, the bar indicator and Cala's "don't restart mid-task" blockers. It also can't be tested by the `Checks/*` scripts.

Now that installs need no privileges, the custom version is small. It verifies one Ed25519 signature over exact bytes, checks a SHA-256, compares versions, and swaps directories atomically with `renameatx_np`. Sparkle's main extras, delta updates and appcast tooling, are not needed for a DMG of a few MB.

## 2. Ownership and who can update (no privilege escalation)

- `install.sh` publishes the bundle as `<installing user>:admin` with mode `u+rwX,g+rwX,o-w` (setuid and setgid bits removed), i.e. 775/664. Before updates existed it was `root:admin` 755.
  - `install.sh` uses `sudo` only when it cannot publish as the user (`can_publish_as_user`: the account is in `admin`, `/Applications` is writable and no entry of an existing bundle is out of the user's reach). It then re-runs the publish step under `sudo` and prints "Administrator access needed". Moving an existing root-owned `Cala.app` into a staging folder needs write access to that directory (for `..`), and so does deleting the old root-owned tree. A user can do neither.
  - From the second install on, everything is group-writable and no password is asked.
- `/Applications` is `root:admin` 775 with no sticky bit (verified with `ls -ld`). So any admin account can rename entries in it, and with group write on the bundle any admin account's Cala can update the shared copy.
  - The updater sets group write only on entries whose effective group is `admin`. In a standard account’s `~/Applications`, a retained `staff` group receives read and directory traversal permissions.
  - A DMG drag or `get-cala.sh` produces `<user>:admin` 755: new entries take the group of their parent folder. Updating such a copy works for its owner, and the update then adds `g+w`.
- **Install path** (`UpdateRules.installPath`, pure):
  - `.ready`: `Cala.app` is in `/Applications` or `~/Applications`, not translocated, not running from the disk image (`AppLocation` in `Lifecycle.swift`). The user can write the bundle folder, its `Contents` and the parent folder (`access(W_OK)`).
  - `.needsAdmin`: A renamed copy or an Applications folder install without the required write access. The UI says "Ask an administrator to install this update, or install it by hand" and links to the release page. Cala never escalates.
  - `.unsupported`: not in an Applications folder.
- **Other accounts.** When one account installs, another account's Cala that is still running compares the on-disk marketing version and then the numeric build with the running copy. `BundleUpdateMonitor.check` relaunches it once it has seen the same newer version on disk for at least 5 s and no `UpdatePolicy` blocker is active (an inactive session waits until it becomes active). It also relaunches with the same wait and blockers when the running build was withdrawn and the restored version is on disk. If the relaunch is cancelled it retries 60 s later.

## 3. Feed

- **URL:** `https://github.com/MineiToshio/cala-taskbar/releases/latest/download/latest.json`.
  - The `latest/download` link is documented for release assets ([GitHub](https://docs.github.com/en/repositories/releasing-projects-on-github/linking-to-releases)).
  - It only follows published releases, never drafts or prereleases ([GitHub](https://docs.github.com/en/rest/releases/releases#get-the-latest-release)), so publishing the draft is the rollout.
  - It is not `api.github.com`, so the unauthenticated limit of 60 requests per hour ([GitHub](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api)) should not apply. That is inferred, so Cala backs off anyway (§7).
- **`latest.json`:** at most 64 KB, with exactly two fields. No unsigned field changes behaviour (finding 5).

```json
{ "manifest": "<base64 of the manifest bytes>", "signature": "<base64 Ed25519 signature>" }
```

- **What is signed:** `"cala-update-manifest-v1\n" + manifestBytes`. Exact bytes mean no JSON canonicalization. The prefix separates this from any other use of the key.
- **Verification:** Cala tries each embedded public key, at most two (primary and recovery). Nothing in the manifest is read before the signature passes.

Manifest (signed):

```json
{
  "schema": 1, "commit": "<40 lowercase hex characters>", "bundleId": "local.cala", "version": "1.1.0", "build": 131,
  "minimumSystemVersion": "14.0", "publishedAt": "2026-12-01T10:00:00Z",
  "dmg": { "url": "https://github.com/MineiToshio/cala-taskbar/releases/download/v1.1.0/Cala-1.1.0.dmg",
           "size": 6123456, "sha256": "<64 hex>" },
  "app": { "unpackedSize": 21000000, "keychainHelperSHA256": "<64 hex>" },
  "notes": { "en": "…", "es": "…" },
  "notesURL": "https://github.com/MineiToshio/cala-taskbar/releases/tag/v1.1.0"
}
```

**Rules** (`UpdateRules.evaluate`, pure, each with a positive and a negative test):
- **Schema and payload:** `schema != 1` → `.manualInstall`. The UI offers the release page, so an old updater never guesses at a newer format. The same result comes from a payload that fails `validPayload` (a size outside 1 byte to 200 MB or an `unpackedSize` of 0, a SHA-256 that is not 64 hex characters, a note over 8 KB, a disallowed URL) and from a manifest whose version or build does not parse.
- **App identity:** `bundleId` must equal the running bundle's (otherwise also `.manualInstall`).
- **Which is newer (finding 10).** `CFBundleVersion` is the git commit count, and `install.sh` and `release.sh` bump it past whatever is installed. A developer's local builds therefore outrank releases by build number. So the comparison is:
  - the marketing version first (numeric `x.y.z`, the `VERSION` file and the tag);
  - the build only when the versions are equal.
  - It is offered only if it is newer than the running copy. Anything else is `.upToDate`, never an error.
- **Freshness:** Cala remembers the highest version it has seen and ignores a manifest below it. An attacker can still replay an older signed manifest that is newer than the running copy, or withhold the feed. That only delays updates, and is accepted.
- **Blocked or skipped:** a `version+build` in `blockedBuilds` (§6) is never offered or installed. `skippedVersion` hides the indicator and turns off auto-install for that version, but **Check for updates** still shows it.
- **macOS version:** `minimumSystemVersion` must be at or below the current macOS, otherwise `.needsNewerMacOS`.
- **URLs:** `dmg.url` must start with `https://github.com/MineiToshio/cala-taskbar/releases/download/`, and every redirect must stay on `https`. Test builds also allow `http://127.0.0.1:<port>/` (§4). Size and hash are signed, so the URL rule is hygiene, not integrity.
- **Limits:** `size` at most 200 MB, each note at most 8 KB (`release.sh` also refuses notes files over 8 KB). Notes render as plain text with inline Markdown only; links that are not `https` are dropped.
- **Feed errors (finding 1):**
  - HTTP 404, 401, or 403 without a rate-limit header → `.feedUnavailable` ("Update information isn't available right now"). It is not `.upToDate`: a missing, private or broken feed must be visible, not silent.
  - 429, or 403 with `Retry-After` or `X-RateLimit-Remaining: 0` → backoff (`.rateLimited`; the Settings row shows the `feedUnavailable` text meanwhile).
  - A transport error → `.offline`.
  - A feed that is over 64 KB, has a bad envelope or a signature that no embedded key accepts → `.verificationFailed`, before any download.

## 4. Keys (finding 6)

**Key file.** The private key exists only in `~/.config/cala/update-signing-key.json` (folder 700, file 600) and in the maintainer's password manager. It never enters the repo or any build. The scheme uses Apple frameworks only:
- **Key:** Ed25519 (CryptoKit `Curve25519.Signing.PrivateKey`), stored as the 32-byte `rawRepresentation`.
- **Passphrase:** read from `/dev/tty` with `readpassphrase(3)` (no echo, never argv or env), at least 12 characters, typed twice when generating. `sign` and `check-key` can also read it from a pipe with `--passphrase-fd` (a terminal descriptor is refused). `ship.sh --save-passphrase` stores it in the login Keychain (service `local.cala.update-signing`, account `update-signing-key.json`) and `release.sh` pipes it from `/usr/bin/security`; if the item is missing or does not open the key, the signer prompts on the terminal (see [release.md](release.md)).
- **Key derivation:** PBKDF2-HMAC-SHA256 (CommonCrypto `CCKeyDerivationPBKDF`), 600,000 iterations, a random 16-byte salt (`SecRandomCopyBytes`), giving a 32-byte key.
- **Encryption:** AES-256-GCM (CryptoKit `AES.GCM.seal`) with a random 12-byte nonce. The AAD is the UTF-8 of `cala-update-key-v1|<iterations>|<salt b64>|<publicKey b64>`, so changing the header or the public key breaks decryption.
- **File format:**

  ```json
  {"format":"cala-update-key-v1","kdf":"pbkdf2-sha256","iterations":600000,"salt":"…","nonce":"…","ciphertext":"…","tag":"…","publicKey":"…"}
  ```

**Generating it (the maintainer runs this in their own Terminal; agents never do):**

```bash
swift scripts/update-sign.swift generate --out ~/.config/cala/update-signing-key.json
```

The command refuses to overwrite an existing file. It prints the public key and the line to add to `packaging/update-public-keys`, which is committed. It reminds the maintainer to save the file and its passphrase in the password manager. Optionally, the same command with `--out ~/Desktop/update-recovery-key.json` makes a recovery key: its public key is committed too, the file goes into the password manager, and the local copy is deleted. If the primary key is lost, the next release is signed with the recovery key and ships a new pair.

**Other subcommands of `scripts/update-sign.swift`:**

| Subcommand | What it does |
|---|---|
| `sign --key FILE --manifest M --out latest.json [--passphrase-fd FD]` | Asks for the passphrase on the terminal unless a descriptor is given. `release.sh` calls it |
| `check-key --key FILE --passphrase-fd FD` | Checks that a passphrase opens the key file. `ship.sh --save-passphrase` uses it |
| `verify --keys packaging/update-public-keys --feed latest.json [--dmg D]` | Checks the signature, and the DMG's size and SHA-256 when given. The keys file must hold one or two keys |
| `verify-release --keys KEYS --feed FEED --dmg D --app APP --tag TAG --commit SHA` | Everything in `verify`, plus: the manifest commit equals the release commit, the tag is `v<version>`, the DMG name and URL are the release's, and the mounted app's Info.plist has the committed keys, the default feed URL, the manifest's version, build, bundle id and minimum macOS, no `CalaUpdateTest*` or `CalaQARegular` key, and the manifest's keychain helper hash. `release.sh` and `publish-github.sh` call it |
| `testkey DIR` | Writes an *unencrypted* throwaway pair marked `"format":"cala-update-testkey-v1"`, for E2E only. It is deleted after the run, and `release.sh` cannot use it: verification against the committed keys fails |
| `selftest` | Round-trips with an in-memory key, rejects a flipped byte, a wrong passphrase and a changed AAD |

**Embedding the public keys.**
- `build.sh` copies the committed keys into Info.plist as `CalaUpdatePublicKeys`, and the feed URL as `CalaUpdateFeedURL`.
- An empty key file means no updater: the Settings row says "This build can't update itself".
- A build with `CALA_UPDATE_TEST=1` is compiled with `-Xswiftc -DCALA_UPDATE_TEST`. Only such a binary accepts:
  - `CALA_UPDATE_PUBLIC_KEYS` and `CALA_UPDATE_FEED_URL` environment values that differ from the committed ones (read only when `CalaUpdateTest=true`);
  - `http://127.0.0.1` URLs;
  - the `CalaUpdateTest*` Info.plist keys for faults and timings (§10).
  
  Such a build also gets `CalaUpdateTest=true`. A release binary ignores all of these.

## 5. Installing (in-process, background queue)

All the work runs on `DispatchQueue(label: "Cala.update", qos: .utility)`. URLSession uses a background delegate queue, and subprocesses wait through their `terminationHandler` with timeouts (hdiutil 60 s, ditto 120 s). The main thread receives state changes and supplies the run-loop health ping. An explicit quit records its transaction synchronously once AppKit commits to exiting. The Switcher's keyboard tap does not run on main: `SessionEventTap` gives it its own thread (`Cala.switcher.tap`), so a blocked main thread does not freeze the tap. The tap handler still hands its commands to main (`DispatchQueue.main.async` in `Switcher.swift`), and the SIGTERM handler (`main.swift`) runs in the main run loop, so blocking main would still stall Cmd/Option+Tab (finding 3).

**Tools (finding 2).** `/usr/bin/lipo` is an `xcrun` shim (78 hard links to one binary) and fails on Macs without the Command Line Tools. The install path uses only:
- **Real OS binaries:** `/usr/bin/hdiutil` and `/usr/bin/ditto`. Both are Mach-O with one link each (verified with `ls -l` and `file`). They run with an environment containing only `PATH=/usr/bin:/bin` and `DEVELOPER_DIR=/var/empty`.
- **Frameworks:**
  - Signature checks: Security (`SecStaticCodeCreateWithPath`, `SecStaticCodeCheckValidity` with `kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode`, `SecCodeCopyDesignatedRequirement`).
  - Info.plist reads: `PropertyListSerialization`.
  - Architectures: `Bundle(url:).executableArchitectures`.
  - Quarantine: `removexattr` instead of `/usr/bin/xattr`.
- The `lipo` in `build.sh` is build-time, on the maintainer's machine, and stays.

**Steps** (`UpdateInstaller`):
1. **Download.** `URLSessionDownloadTask` into an exclusive UUID-named DMG under `~/Library/Caches/local.cala/Updates/<version>-<build>/` (a cached image of the offered version is reused, and the images of other versions are removed, `DownloadFile.removeSuperseded`). Each cache component is opened relative to its parent without following links. The transfer writes through its open file descriptor and cleanup unlinks only the original inode.
   - Before starting, `volumeAvailableCapacityForImportantUsage` of the target volume must be at least `size + 2 × unpackedSize + 100 MB`, else `.diskFull`.
   - If the connection drops, `resumeData` is kept in memory for **Try again**.
   - The timeout is 300 s.
2. **Verify the file.** Opened with `O_NOFOLLOW`. Size and SHA-256 must match the signed manifest, else `.verificationFailed` and the file is deleted. No partial file is ever used.
3. **Stage privately (finding 4).**
   - Open the target's parent folder: `dirfd = open(parent, O_DIRECTORY | O_NOFOLLOW)`.
   - Record the target's `(st_dev, st_ino)` with `fstatat(dirfd, "Cala.app", AT_SYMLINK_NOFOLLOW)` and refuse if it is a symlink.
   - Create `mkdtemp("<parent>/.cala-update.XXXXXXXX")`. It is mode 700 and owned by this user, so other accounts cannot enter it.
   - Lock: `openat(dirfd, ".cala-update.lock", O_CREAT | O_RDONLY | O_NOFOLLOW | O_CLOEXEC, 0664)` plus `flock(LOCK_EX | LOCK_NB)`. If another account is installing, the result is `.busy`.
   - Under the lock, re-read the installed version and build, and reconcile an earlier interrupted attempt (§6). If the installed build is already at or above the manifest, the result is `.upToDate` (a success); if a transaction is still pending, `.busy`.
4. **Mount and copy.**
   - `hdiutil attach -nobrowse -readonly -noautoopen -mountpoint <private-work>/mnt <verified file>`
   - `ditto <private-work>/mnt/Cala.app <private-work>/Cala.app`
   - Detach, with a forced detach on timeout. `ENOSPC` gives `.diskFull`.
5. **Check the staged app:**
   - The code signature is valid (the Security calls above).
   - Bundle id, `CFBundleShortVersionString` and `CFBundleVersion` equal the manifest's, and `CFBundleExecutable` is `Cala`.
   - Its architectures include this Mac's.
   - `LSMinimumSystemVersion` is at or below the current macOS.
   - Its designated requirement string equals the installed one (`identifier "local.cala"`), which keeps TCC grants ([TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements.md)).
   - **Keychain helper, depending on how the installed copy is signed (finding 13; `build.sh` re-signs the helper only in Developer ID mode):**
     - Ad-hoc (no Team ID): `Contents/Helpers/cala-keychain` must have the same SHA-256 as the installed helper and as `keychainHelperSHA256`. Partitions trust it by cdhash ([forum](https://developer.apple.com/forums/thread/845980)).
     - Team ID: same Team ID and identifier `local.cala.keychain`.
6. **Normalize.**
   - `removexattr("com.apple.quarantine")` recursively. URLSession files are not quarantined anyway ([Eclectic Light](https://eclecticlight.co/2020/10/29/quarantine-and-the-quarantine-flag/)).
   - Set the group to `admin` when this user belongs to it, then normalize each entry. Group write requires the admin GID.
   - `fsync` the stage folder.
   - In test builds, `CalaUpdateTestFault=before-swap` aborts here.
7. **Swap.**
   - Place the validated incoming bundle directly in `<stage>/previous/Cala.app`. Write and synchronize the pending record and wait for the verified private helper to acknowledge the inherited lock (§6). For an automatic install, sample the current policy again.
   - Check the target's `(st_dev, st_ino)` again; if it changed, `.busy`.
   - `renameatx_np(previousFD, "Cala.app", parentFD, "Cala.app", RENAME_SWAP)`. It is atomic: there is always a complete bundle at the path. `EPERM` or `EACCES` gives `.blockedByMacOS` (App Management) and leaves the target as it was.
   - The old inode is now at the recorded backup location. Confirm its identity before reporting success.
   - In test builds, `CalaUpdateTestFault=after-swap` aborts here.
8. **After the swap (finding 14).** Failures here are warnings in `debug.log`. The result is still `.installed`, for example if the mount can't be removed or the cache can't be cleaned.

The UI shows **Restart now** only when a blocker is open (step 9 below). Otherwise the app relaunches:
- If the user started the install and the only blocker is Settings, the update window or the updater itself, Cala validates the backup and live helper and calls `NSApp.terminate`, with the clean-exit marker and the Dock and menu bar restored. Never `kill`.
- If the Zones editor, onboarding or a modal is open, the UI says "Installed. Cala restarts when you close <x>." It relaunches when that blocker clears, through a call from `UpdateService`. The updater owns this restart while its transaction is pending.
- Between the swap and the relaunch, the Keychain helper refuses the old process with exit 77 (`MailKeychain.isRestartingForUpdate`, set by `UpdateService.pendingRestart`). While it is set, Mail shows "Restarting to finish the update" instead of an error.

## 6. Crash at launch: rollback, blocked builds, skip (findings 7, 8)

Before the exchange, the installer writes `~/Library/Application Support/Cala/update-pending.json` and syncs the file and its directory. The original identity comes from the installed bundle under the Applications lock.

```json
{"from":"1.0.0+120","to":"1.1.0+131","previous":"<stage>/previous/Cala.app","transaction":"<UUID>","backupID":"<device>:<inode>","executableID":"<device>:<inode>"}
```

1. The installer runs `cala-update arm --pending FILE --pid PID --target APP` from its verified copy of the installed bundle inside a per-user 0700 temporary directory. Standard input inherits the already-locked file description. The lock file stays at the same inode across transactions.
2. The helper pins both bundle directories, checks their versions and the backup signature, reads the blocked list, and reserves the replacement block list and rollback sentinel. It acknowledges readiness over a pipe. A failed launch, negative preflight or missing acknowledgement leaves the running app in place.
3. The helper holds the install lock while waiting for the old PID to exit, including a deferred restart. If the helper exits early, Cala opens the recorded backup directory, verifies its inode and copies the helper bytes from an open file descriptor to private storage. It checks the digest against the originally verified helper and checks the signing identifier before executing it.
4. LaunchServices has ten seconds to open the new build. A successful open starts a fresh 120-second health interval. After 20 seconds the main run loop dispatches a ping to the update queue. That queue validates the journal, resolves the running bundle path against the transaction's install path, and compares the executable vnode mapped at the process's Mach header with the installed executable and the recorded device/inode pair. It writes `healthy <device>:<inode>` to `update-up-<UUID>`. A voluntary quit writes `quit <device>:<inode>` before exit using the same checks. Either receipt closes the transaction and discards its backup. A quit leaves Cala closed. The receipt writer and helper compete for the same transaction marker with an exclusive hard link. The first valid receipt or rollback claim wins even if the other process is suspended.
5. On launch failure or timeout the helper validates the pinned backup, sets `update-rollback` and publishes the failed build. It sends SIGTERM to this user's processes running the target executable. A process still present after 15 seconds may receive SIGKILL during rollback only. The helper checks its PID, owner, executable and process start time again, waits for exit, then exchanges the bundles. Transient stop or swap errors retry with backoff while the same helper retains the install lock and rollback sentinel. Only the verified restored bundle is reopened. If LaunchServices fails, the helper can start its executable directly.
6. Dock recovery depends on the bar setting. `DockControl.hide` saves the previous autohide and delay before applying Cala's override. With the bar disabled, `ModuleRegistry.launch` calls `DockControl.restoreAfterCrashIfNeeded`, which restores a pending override when the current values still match Cala's. With the bar enabled, `BarModule` calls `DockControl.applyOnLaunch` and preserves the backup for subsequent cleanup. These paths allow recovery when forced termination bypasses the failed process's quit handlers.
7. The helper reserves an empty file in the private stage, then renames it to `<install parent>/.cala-blocked-<version>+<build>` on rollback. Every account reads those filenames under the shared install flock when evaluating a cached or fetched offer and preparing an install. The installer checks again under its exclusive lock. Each build gets a separate marker so permissions on a previous account's marker cannot prevent recording another build. The profile's `update-blocked.json` remains the source of its rollback history. If local publication fails, the restored build reconciles the surviving pending journal under the install lock. If the incoming build is still installed and passes its launch check after an interruption, Cala completes that update under the install lock and lifts any block on that build. A pending record left by a copy that has since been moved is only cleared. An interrupted preparation that never exchanged the bundles leaves the update eligible for retry.
8. If another installer has replaced A→B with C, startup or the next install validates C's signature and bundle identity, checks the recorded private backup, closes the obsolete journal and discards its stage. C stays installed. Older journals derive their target from the backup path and can receive a fresh identity-bound receipt.
9. Before AppKit, modules or cleanup start, every Cala process attempts an exclusive nonblocking flock in the Darwin per-user temporary directory keyed by the login security session. A contender exits immediately. The kernel releases the descriptor on exit. Normal relaunch waits for the old PID, so the new process can acquire the same lock.

**RESIDUAL RISK.** A reboot after the swap removes the in-memory helper. If the new build then aborts before its first `UpdateService.start`, startup reconciliation never runs. The backup and journal remain on disk, but automatic rollback is unavailable in that window.

## 7. Schedule and deferral

- **When:** checks run only with `updateChecks` on and `installPath == .ready || .needsAdmin`. The first check is 2–10 minutes after launch (random), then every 24 h ± 2 h, and again on wake if one is overdue.
- **Shared block list:** an automatic check waits until the `.cala-blocked-*` markers (§6) can be read. While another account holds the install lock the state is `busy`, and Cala retries.
- **Backoff:** after a failure, 1 h, then 2 h, 4 h … up to 24 h, and never sooner than a `Retry-After`. **Check for updates** works at any time, at most once a minute.
- **Network:** an ephemeral URLSession with no cookies. Background requests set `allowsConstrainedNetworkAccess = false`. The User-Agent is `Cala/<version>`.
- **Blocker:** new `UpdatePolicy.Blocker.updater` ("update in progress"). It is set while the window is open, a download runs or an install runs, so `BundleUpdateMonitor` never relaunches in the middle of one.
- **Automatic install:** off by default. When on, it needs all of the following (`UpdateRules.autoInstall`, pure):
  - Path `.ready`, not skipped, not blocked.
  - Every `UpdatePolicy` blocker clear.
  - Idle for at least 10 minutes: `CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: kCGAnyInputEventType)`.
  - No `PreventUserIdleDisplaySleep` assertion held by another process (`IOPMCopyAssertionsStatus`), which means no video or presentation running.
  - The same preference, idle, presentation and blocker checks run immediately before exchange and again before an automatic restart. An explicit Restart now remains available.

## 8. UI (all strings `tx("en","es")`)

**Indicators.** At least one is always visible, because the status item shows whenever the bar is off (`ModulePlan.showsStatusItem`). They appear when an update is available and not skipped.
- **Bar:** `UpdateButton`, drawn like a tray cell so it weighs no more than the clock or the battery: a 14 pt monochrome `arrow.down.app` over the new version in 9.5 pt, at the tray's 85 % ink, with a 6 pt dot in the theme accent (the same signal as the Settings sidebar dot). It uses the tray's hover highlight, has no animation and never escalates while it waits. The tooltip reads "Cala \(v) is available. Click to see what's new and install it." / "Cala \(v) está disponible. Haz clic para ver las novedades e instalarla." It sits right after the `Spacer`, before the Join pill, tray and clock (`BarView.body`), so it does not need the Tray module. Its frame id is `updateID = "__update"`, and the primary-click branch for that id in `BarModule` opens `UpdateWindowController`. Accessibility label: "Cala \(v) update available" / "Actualización de Cala \(v) disponible".
- **Bar right-click menus** (`BarModule.itemMenu` and `BarModule.settingsMenu`) and **status item menu** (`StatusItem.menuNeedsUpdate`), through `UpdateWindowController.menuItem()`: the first item is "Install Cala \(v)…" / "Instalar Cala \(v)…".
- **Status item glyph:** gets a small dot, composited and still a template image.
- **Settings sidebar:** a 5 pt dot after "Help and diagnostics" (`SidebarItem` in `SettingsWindow.swift`), only while the offer is available (not skipped).

**Update window** (about 420×380). It is shared with the Settings card.
- Title: "Cala \(v) is available" / "Cala \(v) está disponible".
- Subtitle: "You have \(cur)." / "Tienes la \(cur).".
- The notes in the current language, then "Full release notes" / "Notas completas".
- Buttons: "Skip this version" / "Omitir esta versión", "Later" / "Más tarde", and the default button "Download and install" / "Descargar e instalar".
- Caption: "Cala restarts by itself. It takes a few seconds." / "Cala se reinicia sola. Tarda unos segundos."

**Settings → Help and diagnostics, first card** (`AdvancedPane` in `Settings/SupportSettings.swift`; text comes from `UpdateState.message` in `UpdateWindow.swift`). The "Cala version" row stays. The "Updates" link row becomes:

| State | Text (en / es) | Action |
|---|---|---|
| idle | Not checked yet / Aún no se ha revisado | Check for updates / Buscar actualizaciones |
| checking | Checking… / Buscando… | — |
| upToDate | Cala is up to date. Checked at \(t). / Cala está al día. Revisado a las \(t). | Check for updates |
| available | Cala \(v) is available. / Cala \(v) está disponible. (+ notes) | Download and install / Descargar e instalar |
| skipped | You skipped Cala \(v). / Omitiste Cala \(v). | Download and install |
| downloading | Downloading… \(p)% / Descargando… \(p)% | Cancel / Cancelar |
| verifying / installing | Verifying… / Verificando… · Installing… / Instalando… | — |
| pendingRestart | Installed. Cala restarts when you close \(x). / Instalada. Cala se reinicia cuando cierres \(x). (\(x) is the Zones editor, Settings, the welcome window, the update window or "the dialog"; two blockers have their own text: "Installed. Cala restarts when this session is active." and "Installed. Cala restarts when you finish dragging.") | Restart now / Reiniciar ahora |
| rolledBack | Cala \(v) didn't start, so \(cur) was restored. / Cala \(v) no arrancó, así que se restauró la \(cur). | Check for updates / Buscar actualizaciones |
| offline | Couldn't reach GitHub. Cala will try again later. / No se pudo conectar con GitHub. Cala lo intentará más tarde. | Try again / Reintentar |
| feedUnavailable | Update information isn't available right now. / La información de actualizaciones no está disponible ahora. | Try again |
| verificationFailed | The download didn't pass the security check, so nothing was installed. / La descarga no pasó la verificación de seguridad, así que no se instaló nada. | Try again |
| diskFull | Not enough free space (needs \(n)). / No hay espacio suficiente (necesita \(n)). | Try again |
| busy | Another account is installing this update. / Otra cuenta está instalando esta actualización. | Try again |
| blockedByMacOS | macOS blocked the update. Allow Cala in System Settings › Privacy & Security › App Management. / macOS bloqueó la actualización. Permite Cala en Ajustes del Sistema › Privacidad y seguridad › Gestión de apps. | Open System Settings / Abrir Ajustes del Sistema |
| needsAdmin | Ask an administrator to install it, or install it by hand. / Pide a un administrador que la instale, o instálala a mano. | Open release page / Abrir la página |
| needsNewerMacOS | Cala \(v) needs macOS \(m) or later. / Cala \(v) necesita macOS \(m) o posterior. | — |
| manualInstall | This version must be installed by hand. / Esta versión se instala a mano. | Open release page |
| unsupported | Updates work when Cala is in Applications. / Las actualizaciones funcionan cuando Cala está en Aplicaciones. | — |
| unavailable | This build can't update itself. / Esta versión no puede actualizarse sola. | View releases online (existing link) |
| failed | Cala couldn't install the update. / Cala no pudo instalar la actualización. | Try again |
| restartFailed | Cala couldn't restart to finish the update. / Cala no pudo reiniciarse para terminar la actualización. | Restart now |

Two switches follow the status row:
- **Check for updates automatically / Buscar actualizaciones automáticamente:** on by default. The caption is honest (finding 15): "Once a day Cala asks GitHub whether there is a new version. GitHub sees your IP address and Cala's version, as with any download." / "Una vez al día Cala pregunta a GitHub si hay una versión nueva. GitHub ve tu dirección IP y la versión de Cala, como en cualquier descarga."
- **Install updates automatically / Instalar actualizaciones automáticamente:** off by default, and disabled while checks are off or the path isn't `.ready`. Caption: "When you're away from the Mac, Cala installs the update and restarts. When it's off, you install with one click." / "Cuando no estás usando la Mac, Cala instala la actualización y se reinicia. Si está apagado, la instalas con un clic."

## 9. Persistence

- **`Config`:** `updateChecks = true` and `updateAutoInstall = false`, owned by `Settings/SupportSettings.swift`.
  - `scripts/check-settings.sh` lists both keys under `Settings/SupportSettings.swift` in its owner table; its PASS message counts every `Config` key by owner (`settings audit: 78/78 keys (55 Settings, 7 other UI, 16 internal)` at the time of writing).
  - Finding 12: the same script also compares a gitignored local file, `build/settings-audit/inventory.md`, when it exists (the block that fails with "inventory.md classifications differ from their current owners"). So the check can pass in a fresh worktree and fail in a checkout that has the file. After merging, the main session adds the two keys to that local file (§11 E0), or deletes it if it is obsolete.
- **UserDefaults key `update.state`:** last attempt, last manual attempt and last success, failure count, `retryNotBefore`, the highest version seen, `skippedVersion`, `blockedBuilds`, the last envelope (shown offline, re-verified when loaded), the downloaded file, whether the install failed, the last result (`Saved` in `UpdateService.swift`). This is machine-local state, not preferences. It resets with `defaults delete local.cala update.state`.
- **Files in `~/Library/Application Support/Cala/`:** `update-pending.json`, `update-up-*`, `update-blocked.json` and `update-rollback` are written by the helper and by Cala (§6).

## 10. Release pipeline (existing scripts, documented in `docs/release.md`)

**`build.sh`**
- Build the `cala-update` target and combine its architectures with build-time `lipo`, like `Cala`. Copy it to `Contents/Helpers/cala-update` and sign it before the app: ad-hoc with `--options runtime --identifier local.cala.update`, or the identity in Developer ID mode.
- Write `CalaUpdatePublicKeys` and `CalaUpdateFeedURL` into Info.plist. With `CALA_UPDATE_TEST=1`, also write the test overrides: `CalaUpdateTest`, `CalaUpdateTestFault`, `CalaUpdateTestUpTimeout`, `CalaUpdateTestIdleSeconds`, `CalaUpdateTestCrashAtLaunch`. They are baked into the plist because environment variables don't reach an app started with `open` (finding 11).
- Add `CALA_BUILD_DIR` (default `build`), so test fixtures are never built into `build/`.
- The test variables, which `build.sh` accepts only together with `CALA_UPDATE_TEST=1`, map to plist keys: `CALA_UPDATE_TEST_FAULT` → `CalaUpdateTestFault` (`before-swap` or `after-swap`), `CALA_UPDATE_TEST_UP_TIMEOUT` → `CalaUpdateTestUpTimeout`, `CALA_UPDATE_TEST_IDLE_SECONDS` → `CalaUpdateTestIdleSeconds`, and `CALA_UPDATE_TEST_CRASH_AT_LAUNCH` → `CalaUpdateTestCrashAtLaunch`, which aborts at the start of `applicationDidFinishLaunching`, before the Watchdog and the modules start.
- `cala-keychain` stays byte-identical.

**`make-dmg.sh`:** honors `CALA_BUILD_DIR`.

**`release.sh [commit]`** (the steps of the whole release, including `ship.sh` and `publish-github.sh`, are in [release.md](release.md))
- Refuses to run with any `CALA_UPDATE_*` variable set, or with `CALA_QA_REGULAR`.
- Builds the chosen commit in a temporary clean checkout (never the working tree), so the manifest's `commit` is the commit that was built.
- Refuses a `VERSION` at or below the highest `v*` tag (finding 10), and a missing or over-8 KB `docs/releases/<version>.en.md` or `.es.md`.
- Needs a non-empty `packaging/update-public-keys`, the key file `~/.config/cala/update-signing-key.json` and the Google OAuth client file (see [tasks.md](tasks.md)).
- Runs every `scripts/check-*.sh` (in parallel unless `CALA_CHECKS_SERIAL=1`), except when `ship.sh` passes `--checked-parent <sha>`, which instead requires that the commit differs from its parent only in `VERSION` and its two notes. `--checks-only` runs just the checks on a copy of the tree.
- After the DMG (notarized unless `CALA_SKIP_NOTARIZE`; ad-hoc builds skip it):
  1. Writes the manifest.
  2. Runs the signer (`scripts/update-signer.sh` compiles and caches it), with the passphrase from the Keychain item or, failing that, typed on the terminal.
  3. Runs `update-sign.swift verify --keys packaging/update-public-keys --feed … --dmg …`.
  4. Mounts the DMG read-only and runs `update-sign.swift verify-release` on the app inside (see the subcommand table in §4): committed keys, default feed URL, no test keys, version, build, tag, commit and the `cala-keychain` SHA-256 (finding 9).
- Also checks the release binary for the updater test notification string (`verify-release-binary.sh`).
- Copies `Cala.app`, the DMG, its `.sha256` and `latest.json` to `build/` (or `CALA_BUILD_DIR`) and prints `CALA_RELEASE_COMMIT=<sha>`.

**`publish-github.sh [--dry-run|--update-draft] [vX.Y.Z]`**
- Copies the DMG, `.sha256` and `latest.json` to a private folder, verifies the feed against the keys of the tagged commit, mounts the private DMG and runs `verify-release` again.
- Needs the tag pushed to GitHub and pointing at that commit.
- Uploads `Cala-<version>.dmg`, its `.sha256`, `latest.json` and a copy named `Cala.dmg`, with both notes files in the body (English, then Spanish). The release stays a draft; `--update-draft` re-uploads to an existing draft, `--dry-run` only verifies.

**After publishing the draft (finding 1, G0):** `ship.sh` already does this: for up to 3 minutes it downloads `releases/latest/download/latest.json` without credentials, compares it with the verified draft feed and runs `verify`, and turns the release back into a draft if that fails. By hand, from a machine that is not logged in, run

```bash
curl -fsSL https://github.com/MineiToshio/cala-taskbar/releases/latest/download/latest.json -o /tmp/l.json
swift scripts/update-sign.swift verify --keys packaging/update-public-keys --feed /tmp/l.json
```

**`install.sh`:** publishes as `$USER:admin` with `g+w` (§2), asking for `sudo` only when it cannot publish as the user, and swaps atomically (`renameatx_np`). With `CALA_INSTALL_PREBUILT=<Cala.app>` it installs that bundle (after `codesign --verify` and the keychain-helper check) instead of building; `ship.sh` uses it with the published DMG, so what is installed is what was published. It refuses a prebuilt bundle whose version is older than the installed one, or whose build number is not higher at the same version. If macOS cannot open the installed app (two attempts), it removes the Dock delay Cala had set and prints the command to open it.

**`scripts/make-update-fixture.sh` (new, test only):** `--out DIR --version V --build N --keys DIR [--corrupt sig|sha|size] [--crash-at-launch]`. It builds with `CALA_UPDATE_TEST=1 CALA_BUILD_DIR=DIR/app` into a DMG and a test-signed `latest.json` in `DIR`, and refuses an output folder inside the repository.

**Bootstrap:** 1.0.0 installs have no updater. The first release with it is installed by hand once. `scripts/get-cala.sh` (the one-line installer in the README) downloads the latest versioned DMG from GitHub, checks its `.sha256` and verifies the bundle before installing it. This path trusts GitHub. The in-app updater also verifies Cala's signed manifest.

## 11. End-to-end plan: the fixture ladder

The rules: one Cala instance only, `build/Cala.app` is never opened, and only the main session runs this after merging. Marketing versions put the fixtures *below* the real `VERSION`, so the final `./install.sh` is never outranked and every fixture outranks the previous one. `$T` is a temporary folder outside the repo, deleted at the end. The owner's Terminal is needed for **[sudo]** steps (`install.sh`) and for watching for dialogs.

| Step | Who | Command / action | Expected |
|---|---|---|---|
| E0 | agent | `scripts/check-*.sh`, `swift build -c release`. Add the two keys to the local inventory if present | All pass |
| E1 | agent | `swift scripts/update-sign.swift testkey "$T/keys"` | Test pair written |
| E2 | agent | Fixtures: `scripts/make-update-fixture.sh --out "$T/f2" --version 0.0.2 --build 2 --keys "$T/keys"`; same for `f3 0.0.3 --crash-at-launch`, `f4 0.0.4 --corrupt sig`, `f5 0.0.5 --corrupt sha`, `f6 0.0.6 --corrupt size`, `f7 0.0.7` (clean), and `f1 0.0.1` (equal to the old build) | `latest.json` and DMG per folder |
| E3 | agent | `mkdir "$T/serve"`, then `python3 -m http.server 8765 --bind 127.0.0.1 -d "$T/serve"` in the background. To serve fixture N, copy its `latest.json` and DMG into `serve/` (the manifest's URL points at `127.0.0.1:8765`) | — |
| E4 | owner (**[sudo]** only if `install.sh` asks) | Record `defaults read com.apple.dock autohide-delay` first. Then `CALA_VERSION=0.0.1 CALA_UPDATE_TEST=1 CALA_UPDATE_PUBLIC_KEYS="$(cat $T/keys/public)" CALA_UPDATE_FEED_URL=http://127.0.0.1:8765/latest.json ./install.sh` | Old build 0.0.1 running. `stat -f '%Su:%Sg %Sp' /Applications/Cala.app` shows `<user>:admin drwxrwxr-x` |
| E5 | owner | Serve f1, then Settings → Check for updates | upToDate |
| E6 | owner | Stop the server, then Check | offline. Then serve an empty folder (404): feedUnavailable |
| E7 | owner | Serve f4, Check | verificationFailed before any download (signature) |
| E8 | owner | Serve f5, then f6, Download and install | verificationFailed after download. Inode of `/Applications/Cala.app` unchanged (`stat -f %i`). No `.cala-update.*` left in `/Applications` |
| E9 | owner | Serve f2, Download and install | **No password dialog.** Relaunch as 0.0.2. One process (`pgrep -x Cala \| wc -l` = 1). Group admin, g+w. `codesign -d -r- /Applications/Cala.app` gives `identifier "local.cala"`. `scripts/verify-keychain-helper.sh /Applications/Cala.app/Contents/Helpers/cala-keychain --cdhash` passes. Dock autohide-delay is unchanged. Stage folder gone after the marker appears. This is the **App Management gate**: if the swap returns blockedByMacOS, stop and report |
| E10 | owner | Serve f3, install | f3 aborts at launch, before modules start. Within the test timeout 0.0.2 is back. Settings shows rolledBack. `update-blocked.json` contains 0.0.3. Check again: not offered. Dock autohide-delay unchanged |
| E11 | owner | Serve f7, press Skip this version | Indicator gone, Settings shows skipped, and the install from Settings still works → 0.0.7 |
| E12 | owner (**[sudo]** only if asked) | Faults: reinstall an old build as in E4, adding `CALA_UPDATE_TEST_FAULT=before-swap` (build.sh bakes it into the plist). Install f2: target inode unchanged. Repeat with `after-swap`: the old process exits at exchange. Its already-armed helper opens the new build and restores the old build on a missing health receipt | As stated |
| E13 | owner | Auto-install: in the E12 build, also set `CALA_UPDATE_TEST_IDLE_SECONDS=30`. Turn **Install updates automatically** on, serve f7, leave the Mac idle. Repeat with a video playing, and with the Zones editor open | It installs while idle, and waits while the video plays or the editor is open |
| E14 | owner | Second admin account: log into the other admin account while the first one's Cala is on 0.0.2. Serve f7 there and install | Works without a password. Back in the first session, its Cala relaunches as 0.0.7 once the session is active |
| E15 | owner | **Permissions and Keychain after each install** (E9, E11, E14): `grep 'launch:' ~/Library/Application\ Support/Cala/debug.log \| tail -1`. This needs a new log line, `launch: version=… accessibility=… screenRecording=…`, from `AXIsProcessTrusted()` and `CGPreflightScreenCaptureAccess()`. Settings → Permissions is all green. A hover preview shows a thumbnail. Option+Tab works. In Mail, Refresh shows **no** "cala-keychain wants to access" dialog, and `debug.log` has no `keychainDenied` or `(77)` after the relaunch | Accessibility and Screen Recording both `true`. No Keychain dialog |
| E16 | owner (**[sudo]** only if asked) | Restore production: `./install.sh`. Stop the server and `rm -rf "$T"` (deletes the test key) | `PlistBuddy -c 'Print :CalaUpdateTest' /Applications/Cala.app/Contents/Info.plist` fails, `CalaUpdatePublicKeys` equals the committed keys, `defaults delete local.cala update.state` |

Password prompts: `install.sh` asks for `sudo` only when the installed bundle is not already user-owned and group-writable, so at most three or four prompts in all (E4, E12 once or twice, E16, fewer once a user-owned copy exists), plus logging into the second account. The in-app updates never ask.

### Driving the updater from a test

In the running fixture's login session, use `swift scripts/update-test-ctl.swift <command>`:

| Command | Action |
|---|---|
| `check` | Check for updates. Fixture builds bypass the one-minute manual check limit. |
| `install` | Download and install the offered version, including a skipped offer. |
| `skip` | Skip this version. |
| `later` | Close the update window. |
| `dump` | Refresh the state file on demand. |

The driver posts `local.cala.test.update` to the distributed notification center with `userInfo["command"]`. Tests can also send the command as the notification's string object. The observer is compiled under `#if CALA_UPDATE_TEST` and starts after updater initialization in a bundle with `CalaUpdateTest=true`. The first snapshot with the current PID signals readiness. Commands run the corresponding UI actions asynchronously.

The hook atomically replaces `~/Library/Application Support/Cala/update-test-state.json` on startup, when the state or offer changes, and on `dump`. Poll for the expected `state` and verify the `pid`, `version` and `build` after a relaunch. Each snapshot includes:

- `state` (the enum case name) and `stateDetail` (its associated values, such as `{"_0":42}` for `downloading`, or `null`).
- `availableVersion` (the current offer, even after skipping, or `null`) and `indicatorVisible` (booleans `bar` and `statusItemBadge`, based on the running bar and status item configuration).
- `settingsStatusTextEN` and `settingsStatusTextES` (the exact Settings caption in each language), `lastError` (the English caption for the current error or blocking state, or `null`) and `timestamp` (ISO 8601).

## 12. Implementation shards

Historical: how the work was split when the updater was built. The contracts below are the original ones; the code has grown since (for example `UpdateManifest.commit`, `InstallResult.deferred`, more `UpdateState` cases, the journal and `arm` mode of the helper). Read the sources for the exact current types.

Three code shards plus docs, with disjoint files. Workers build and run checks only. They never run `install.sh`, launch Cala, run `--snapshot`, or open `build/Cala.app`.

**Order:** A and B run in parallel. C starts at the same time, against A's frozen contract, and its acceptance runs after A is merged. Then D, then E2E (§11).

### A. Core: feed, rules, signature, installer
- **Files:**
  - `Sources/Cala/UpdateVersion.swift` (Foundation)
  - `Sources/Cala/UpdateFeed.swift` (Foundation)
  - `Sources/Cala/UpdateRules.swift` (Foundation)
  - `Sources/Cala/UpdateSignature.swift` (Foundation and CryptoKit only)
  - `Sources/Cala/UpdateInstaller.swift` (Foundation, Darwin, Security)
  - `Checks/UpdateCore/main.swift`, `Checks/UpdateInstall/main.swift`
  - `scripts/check-update.sh`: add two compile units and keep the current one. Enforce the import rule per file.
- **Contract:**

  ```swift
  struct UpdateManifest: Codable, Equatable { schema, commit, bundleId, version, build: Int, minimumSystemVersion, publishedAt: Date,
                                               dmg: Asset /*url,size,sha256*/, app: AppInfo /*unpackedSize,keychainHelperSHA256*/,
                                               notes: [String: String], notesURL: URL? }
  enum UpdateSignature { static let domain: Data
      static func verify(feed: Data, publicKeys: [Data]) throws -> (manifest: UpdateManifest, bytes: Data) }
  struct AppVersion: Comparable { init?(version: String, build: String) }      // version first, then build
  enum UpdateEvaluation: Equatable { case upToDate, available(UpdateManifest), skipped(UpdateManifest),
      manualInstall, needsNewerMacOS(String) }
  enum FeedFailure: Equatable { case offline, feedUnavailable, rateLimited(retryAfter: TimeInterval?), tooLarge }
  enum UpdateRules {
      static func evaluate(_ m: UpdateManifest, running: AppVersion, bundleId: String, os: OperatingSystemVersion,
                           highestSeen: AppVersion?, skipped: String?, blocked: Set<String>, testURLs: Bool) -> UpdateEvaluation
      static func classify(status: Int, headers: [String: String], error: URLError?) -> FeedFailure?
      static func nextCheck(now: Date, lastAttempt: Date?, failures: Int, retryAfter: TimeInterval?, jitter: Double) -> Date
      static func autoInstall(enabled: Bool, path: InstallPath, idleSeconds: Double, blockers: Int, presenting: Bool,
                              skipped: Bool, blocked: Bool, idleThreshold: Double) -> Bool
      static func installPath(location: AppLocationKind, bundleWritable: Bool, parentWritable: Bool) -> InstallPath }
  enum InstallPath { case ready, needsAdmin, unsupported }
  enum InstallResult: Equatable { case installed(previous: URL), upToDate, deferred, verificationFailed(String), diskFull(Int64),
      busy, blockedByMacOS, failed(String) }
  final class UpdateInstaller {   // all work on its own queue; completion on main
      init(target: URL, tools: InstallerTools = .system, faults: InstallerFaults = .none)
      func install(manifest: UpdateManifest, dmg: URL, completion: @escaping (InstallResult) -> Void) }
  ```

  `InstallerTools` wraps hdiutil, ditto and the code-signature checks, so tests can substitute them.
- **Acceptance:**
  - Every rule in §3, §5 and §7 has a positive and a negative test.
  - The RFC 8032 §7.1 vectors are copied from the RFC (https://www.rfc-editor.org/rfc/rfc8032#section-7.1). Tests also cover a flipped byte, a missing prefix and a wrong key.
  - Version-first comparison, including "developer build number above the release".
  - 404, 401 and 403 give `feedUnavailable`. 429 and 403 with rate-limit headers give `rateLimited`.
  - Installer, on fake bundles in a temp folder, with real ad-hoc `codesign --sign -` at test time: the swap works. `before-swap` and `after-swap` leave a target that is byte-identical or fully new. A symlinked target is refused, a changed inode gives `busy`, a held lock gives `busy`, and a changed keychain helper gives `verificationFailed`. Pre-swap failures clean their staging directories. The permanent lock file remains. Cleanup errors after the swap still return `installed`.
  - No `/usr/bin/lipo`, `xcrun` or PlistBuddy in the sources (grep in the check).
- **Check:** `scripts/check-update.sh`

### B. Pipeline, key tool, rollback helper
- **Files:**
  - `Package.swift`: add executable target `cala-update`.
  - `Sources/CalaUpdateHelper/main.swift`: `watch` and the swap, self-contained.
  - `Checks/UpdateHelper/main.swift`, `scripts/check-update-helper.sh` (new)
  - `build.sh`, `install.sh`, `scripts/make-dmg.sh`, `scripts/release.sh`, `scripts/publish-github.sh`
  - `scripts/update-sign.swift`, `scripts/make-update-fixture.sh`
  - `packaging/update-public-keys` (empty until the maintainer generates a key)
  - `docs/release.md`, `docs/releases/README.md`
- **Contract:**
  - The helper CLI and files from §6. The watchdog contract: if `update-rollback` exists, it does not relaunch. Shard C adds that line to `Watchdog.swift`.
  - `update-sign.swift` subcommands and the key format from §4. Shard A verifies its output.
  - Info.plist keys from §4 and §10.
- **Acceptance:**
  - `update-sign.swift selftest` passes. A feed it signs verifies with A's `UpdateSignature` (cross-check in `check-update-helper.sh`, once A is merged).
  - The helper `watch` test, using fake bundles, a fake `open` (injected only under `-DCALA_UPDATE_TEST`) and short timeouts: the marker path deletes the stage; the timeout path swaps back, writes `update-blocked.json` and publishes the install-wide block. A SIGTERM-resistant fixture verifies the rollback-only escalation. A transient swap failure still reopens the restored build exactly once.
  - A test build contains `Contents/Helpers/cala-update`, and `codesign --verify --deep --strict` passes.
  - The `cala-keychain` cdhash is unchanged.
  - `CALA_UPDATE_TEST=1 scripts/release.sh` exits non-zero before building. A key file with no keys gives an Info.plist with no `CalaUpdatePublicKeys`.
- **Check:**

  ```bash
  scripts/check-update-helper.sh && \
  CALA_UPDATE_TEST=1 CALA_BUILD_DIR="$TMPDIR/cala-b" CALA_UPDATE_FEED_URL=http://127.0.0.1:8765/latest.json ./build.sh && \
  codesign --verify --deep --strict "$TMPDIR/cala-b/Cala.app" && \
  scripts/verify-keychain-helper.sh "$TMPDIR/cala-b/Cala.app/Contents/Helpers/cala-keychain" --cdhash && \
  ! CALA_UPDATE_TEST=1 scripts/release.sh
  ```

### C. App: service and UI
- **Files:**
  - `Sources/Cala/UpdateService.swift`, `Sources/Cala/UpdateWindow.swift` (new)
  - `Sources/Cala/UpdatePolicy.swift` (the `.updater` blocker), `Sources/Cala/BundleUpdateMonitor.swift`, `Checks/Update/main.swift`
  - `Sources/Cala/Config.swift`, `scripts/check-settings.sh`, `Sources/Cala/Settings/SupportSettings.swift`
  - `Sources/Cala/StatusItem.swift`, `Sources/Cala/BarView.swift`, `Sources/Cala/BarModule.swift`, `Sources/Cala/SettingsWindow.swift`
  - `Sources/Cala/main.swift`: start and stop the service, the `launch:` log line, the crash fault, Snapshots fixtures for every state.
  - `Sources/Cala/Lifecycle.swift`: ordinary relaunches. UpdateService terminates only after verifying its armed helper.
  - `Sources/Cala/Watchdog.swift`: the `update-rollback` check.
  - `Sources/Cala/MailService.swift`: exit 77 while `pendingRestart`.
- **Contract:**

  ```swift
  final class UpdateService: ObservableObject {
      static let shared
      @Published var state: UpdateState
      @Published var available: UpdateManifest?
      @Published var pendingRestart: Bool
      func start(store: ConfigStore)
      func stop()
      func checkNow()
      func install()
      func skip()
      func later()
      // added since: retry(), cancel(), restartNow(), setWindowOpen(_:), recordVoluntaryQuit()
  }
  ```
- **Acceptance:**
  - All strings use `tx`. `scripts/check-settings.sh` audits every `Config` key (78/78 at the time of writing: 55 Settings, 7 other UI, 16 internal).
  - No synchronous wait on main: grep for `waitUntilExit` and `.sync` outside `UpdateInstaller`.
  - The blocker test passes.
  - Every §8 state has a Snapshots fixture. The main session renders and reviews them.
- **Check:** `scripts/check-update.sh && scripts/check-settings.sh && swift build -c release`

### D. Docs (after merge)
- **Files:** `docs/architecture.md` (the module and check tables, the update section), `docs/configuration.md` (keys and state), `docs/troubleshooting.md` (feedUnavailable, blockedByMacOS, rollback, `update-blocked.json`), `docs/features.md`, `README.md`, `README.es.md` (an Updating section, and the privacy paragraph in `README.md` mentioning the daily check).
- **Acceptance:** matches the merged behavior.
- **Check:** review. Docs-only, so no install.

## Red-team findings: disposition

| # | Disposition |
|---|---|
| 1 | Agreed: §3 `feedUnavailable` and the G0 command in §10 |
| 2 | Agreed for install time. Confirmed: `/usr/bin/lipo` has 78 hard links (the xcrun shim), while `codesign`, `ditto`, `hdiutil` and `xattr` are single real binaries. The install path uses Security calls and `removexattr`, and keeps only `hdiutil` and `ditto`. Build-time `lipo` in `build.sh` stays (maintainer toolchain) |
| 3 | Agreed. The tap has its own thread (`SessionEventTap`), but its commands are dispatched to main (`Switcher.swift`). Everything in §5 runs off main |
| 4 | Agreed. `/Applications` is `drwxrwxr-x root:admin` with no sticky bit (verified). §5 step 3 and step 7 cover it |
| 5 | Agreed: two-field envelope, `schema` signed |
| 6 | Resolved by the encrypted key file (§4) |
| 7, 8 | Agreed: §6 |
| 9 | Agreed: §10 checks the mounted DMG, and fixtures build outside `build/` |
| 10 | Agreed. Confirmed in `install.sh` (the build-number bump past the installed build). Version first, and `release.sh` refuses a non-increasing `VERSION` |
| 11 | Agreed: the ladder, faults baked into the plist, `get-cala.sh` left out of the ladder, prompts counted |
| 12 | Agreed. Confirmed in `check-settings.sh` (the `inventory_path` block). Config, settings and service are one shard (C), and the local inventory is a main-session step (E0) |
| 13 | Agreed. Confirmed in `build.sh` (the Developer ID branch re-signs the helper). The check depends on how the copy is signed (§5 step 5) |
| 14 | Agreed: §5 step 8 |
| 15 | Agreed: the §8 caption |
