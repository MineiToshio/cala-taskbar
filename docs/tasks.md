# Tasks (Google Tasks)

The Tasks tray item shows the pending tasks of the Google Tasks lists the user picks, and adds, completes, dates, renames and deletes them. It can also create a list. It talks to the [Google Tasks API](https://developers.google.com/workspace/tasks/reference/rest) directly from the Mac. There is no Cala server. For what the user sees, read [features.md](features.md#tasks).

## Files

| File | Contents |
|---|---|
| `TasksCore.swift` | Foundation only, checked by `scripts/check-tasks.sh`: API models, `TaskDay` (date-only due days), buckets and labels, ordering with subtasks, the tray count, the OAuth URL and form bodies, the loopback redirect parser, request builders and HTTP outcome rules |
| `TasksTransport.swift` | Network settings, removal and revocation of the saved sign-in, and the cleanup of responses older versions cached; checked by the same script |
| `TasksService.swift` | `TasksService` (main actor): sign-in, the token in the Keychain, the state file, sync, optimistic edits. `OAuthLoopback`: the one-shot local server for the redirect |
| `TasksViews.swift` | Tray glyph, panel, task rows, and Settings → Integrations → Tasks |

## Google Cloud project

- Project `cala-taskbar` (owner's account), Google Tasks API enabled.
- Google Auth Platform: app name "Cala", audience **External**, status **Testing**. The `auth/tasks` scope is classified as **sensitive** (not restricted), so verification has no security assessment.
- OAuth client "Cala macOS", type **Desktop app**. Its id and secret live in `~/.config/cala/google-oauth-client.json` (`{"client_id": …, "client_secret": …}`, mode 600) and are **never committed**: GitHub secret scanning flags `GOCSPX-` secrets. `build.sh` reads that file (or `CALA_GOOGLE_CLIENT_ID` / `CALA_GOOGLE_CLIENT_SECRET`, or `CALA_GOOGLE_OAUTH_FILE`) and writes `CalaGoogleClientID` / `CalaGoogleClientSecret` into Info.plist. `release.sh` refuses to build a release without it. A build without it shows "Not available in this build".
- For an installed app Google does not treat the client secret as confidential ([RFC 8252](https://www.rfc-editor.org/rfc/rfc8252) §8.5). PKCE protects the code exchange.

### Testing mode limits

- Only accounts listed under Audience → **Test users** can sign in (at most 100). Anyone else gets "Access blocked … Error 403: access_denied". Add testers in the console.
- In Testing, Google expires refresh tokens after **7 days**. Cala then shows "Sign in again" (tray glyph with "!"). Publishing the app (Audience → Publish app) removes the expiry. Until verification, users see the "Google hasn't verified this app" screen and the 100-user cap stays.
- To open Tasks to everyone: complete Branding (home page, privacy policy, authorized domain), publish, and submit the sensitive-scope verification (about 10 business days, free).

### Quota

Tasks API: 50,000 queries per day per project, for all users together, with no billing account. When the quota runs out Google throttles until midnight Pacific time. Cala shows "Google Tasks is busy". Per user, a background sync costs 1 list call plus 1 call per shown list every 10 minutes, plus the same on panel open (at most once every 30 s), on wake and per edit. That is about 300 to 450 calls a day with two lists.

## Sign-in

1. `connect()` makes a PKCE verifier (64 random bytes, base64url) and its S256 challenge, plus a random `state`.
2. `OAuthLoopback` listens on `127.0.0.1` on a free port (Network framework). The browser opens `accounts.google.com/o/oauth2/v2/auth` with scopes `openid email https://www.googleapis.com/auth/tasks`, `access_type=offline` and `prompt=consent` (so a reconnect always returns a refresh token), with `login_hint` when reconnecting.
3. The loopback answers only `GET /` with the matching `state` (anything else gets a 404 and is ignored), shows a "You can close this tab" page and hands back the code or `access_denied`. It gives up after 5 minutes.
4. The code goes to `oauth2.googleapis.com/token` with the verifier. The response must carry a refresh token, an access token, an ID token with an email, and **the Tasks scope**. Google's consent screen lets people untick the Tasks box. Without it the sign-in is refused with "tick the Google Tasks box".
5. The refresh token is saved through the Mail Keychain helper (`cala-keychain`, service "Cala Mail", account `google-tasks:<email>`), so updates do not prompt (see [architecture.md](architecture.md#code-signing-and-permissions)). The email, the shown list ids and the selected list go to `tasks-google.json` in the support folder. The access token stays in memory.

Access tokens refresh one minute before they expire. A 401 refreshes once and retries. `invalid_grant` (revoked, expired, password change) moves the account to **needs sign-in**. The account stays listed, and the tray shows "!". Disconnect clears the Keychain item and then revokes the token at `oauth2.googleapis.com/revoke`. If the Keychain refuses, the account stays listed with the error. Without a connection the account is still removed from this Mac. When the access could not be ended at Google, Tasks settings says once that it can be removed from the Google Account; there is no notice when it worked. Signing in with a different account removes and revokes the previous sign-in. A confirmed uninstall disconnects too (`disconnectForUninstall`).

Requests use an ephemeral `URLSession` with no cache and no cookies (`TasksTransport.configuration`). Once per install, Cala also deletes the Google Tasks and token responses that older versions left in its shared URL cache (`removeLegacyResponses`; done when the `tasksURLCacheMigrated` key in UserDefaults is set).

## Sync and edits

- The `tasks` tray service (`TrayServicePlan`) runs while the Tasks item is in the bar or More, after the welcome. It refreshes on start, every 10 minutes, on wake and when the panel opens if the last sync is older than 30 s. When the tray service is stopped, opening Tasks settings or connecting reads the lists once.
- A refresh reads every list (pages of 100) and then the **pending** tasks of each shown list in parallel (`showCompleted=false`). Lists deleted elsewhere drop out of the shown set.
- A read stops after 20 pages or 2,000 tasks. If Google has more, the list keeps its earlier rows, does not count as synced and shows "Incomplete list" until a full read.
- Completing a task also completes its pending subtasks (one PATCH each), as Google's apps do. `TasksLogic.completedRows` groups the Completed section: completed subtasks under their completed task, or standing alone with the pending parent's title.
- A new task goes first; a new subtask goes last under its task (`previous` = its last subtask). Drag and drop moves a task among its siblings with `POST …/tasks/{id}/move` (`TasksLogic.moved` picks the place), shows the new order at once with stand-in positions, then reloads the list for Google's positions. Subtasks fold like an accordion: the panel keeps one expanded task in memory (reset when it closes), set by the count chip, by opening a task or by adding a subtask.
- Completed tasks load only when the Completed section is opened: completed in the last 14 days, `showHidden=true`, because tasks completed in Google's own apps are hidden. The newest 30 are shown.
- Edits are optimistic: add a task or a subtask (`parent` query parameter, one level as in Google; a `local-` row until Google answers), complete or reopen, set or clear the due day, edit the title and details in place (click a task; saved once when the edit ends), delete (with its subtasks). Cala sends only the title and details changed in the editor. A failure puts the row back and shows a notice under the add field. Failed submissions can be recovered in their composer or task editor while Cala is running. Closing the panel discards new-task text that was never submitted.
- Due dates are days only. Google ignores the time, so Cala writes midnight UTC and reads the first 10 characters (`TaskDay`). This keeps the same day in every time zone.
- The tray number counts pending tasks due today or earlier across the shown lists.

## Logging

`debug.log` lines start with `tasks:`. They record sign-in, errors (`server(403)`, `missingScope`, …) and one line per Google call with the HTTP method, a generic route name (never an id), the status, the byte count and the time (`tasks: GET /tasks/v1/lists/{list}/tasks status=200 bytes=… 120 ms`; `failed code=…` when the request itself failed). Response bodies, tokens, task titles and list names are never logged. The same call facts go to `ReportLog` (`ReportLog.record(.tasks(…))`) for problem reports, without Google data.

## Checks

`scripts/check-tasks.sh` covers due days across time zones and month ends, buckets and labels in both languages, ordering with subtasks and orphans, the tray count, JSON decoding, the OAuth URL (scopes, PKCE, no secret in the URL), form bodies, the ID token email, the loopback parser (state, paths, methods), request URLs and bodies, HTTP outcomes, and the transport rules (no cache or cookies, removal of cached responses, revocation, removal of the sign-in). Not covered: the real network, the browser and the Keychain helper. Those need the installed app and a test account.
