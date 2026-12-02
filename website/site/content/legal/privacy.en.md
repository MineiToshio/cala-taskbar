# Privacy Policy

Effective 1 December 2026.

PandaTrack is the data controller for the Cala app and website. Contact us at [hello@pandatrack.app](mailto:hello@pandatrack.app).

## What stays on your Mac

The Cala app has no usage analytics. It stores your settings on your Mac and processes window information, window previews, system readings and disk readings locally. Cala uses macOS Location permission to show nearby Wi-Fi network names. It does not read your geographic location. You can use Cala to join a Wi-Fi network or connect a paired Bluetooth device.

## Problem and crash reports

If your copy of Cala supports reporting, **Report a problem** opens a form. Pressing **Send** sends your message, its category and any reply email you enter to Sentry. We use reports to investigate problems and your email to reply.

Every report includes the Cala version and build, macOS version, Mac model, processor architecture, memory, language and region, display count, permission status and selected Cala settings. A problem report also includes recent Cala logs by default. You can review the attachment or leave it out before sending.

When Cala reopens and finds a new crash log, the default is **Ask me**. You can review the report, send it or decline. In **Settings → Help and diagnostics → Advanced options**, choose **Send without asking** to send future crash reports to Sentry automatically, or **Never send** to turn crash reporting off. Each crash report includes the crash log, diagnostics and recent activity, which can name apps. Cala adds a crash summary when it can read the stack trace.

Cala masks common identifiers such as email addresses and your local username in technical text. Its logs can still contain Google task or list IDs in request paths and excerpts from Google’s error responses. These can reach Sentry in a problem report with logs attached or in a crash report, including one sent automatically.

## Google Tasks and calendar

Connecting Google Tasks opens Google sign-in in your browser. Google returns a sign-in code to Cala on your Mac. Cala requests sign-in and email access (`openid` and `email`) to identify your account, and read/write access to all your Google Tasks (`https://www.googleapis.com/auth/tasks`). This lets you create lists and add, edit, reorder, complete or delete tasks.

Cala uses HTTPS to sync list names and IDs with Google and load tasks from the lists you choose. It reads task titles, notes, due dates and completion status. It refreshes while Tasks is active, loads recently completed tasks when you open that section, and sends your edits to Google. **Open in Google Tasks** opens the task’s link in your browser.

Cala keeps the working task lists and tasks in memory. It saves your Google email and list selections in a local settings file. It stores the refresh token in your Mac’s Keychain and uses it to renew the temporary access token it holds in memory.

To disconnect, choose **Settings → Integrations → Tasks → Disconnect**. Cala clears the account and list selections, attempts to delete the Keychain token, and asks Google to revoke access if the refresh token is in memory. Your tasks stay in Google Tasks. To revoke access yourself, select Cala in [your Google Account’s linked apps](https://myaccount.google.com/linkedapps), review its access and remove it. Disconnecting does not erase earlier diagnostic logs or reports. You can email us to request deletion of a report you sent.

Calendar uses a separate macOS permission. With full calendar access, Cala reads events from the calendars you select in macOS through EventKit, including Google calendars you have added there. It shows titles, times and locations and looks for meeting links in event URLs, locations and notes. **Join** opens the meeting link. You can edit events in Calendar or withdraw Cala’s permission in macOS System Settings. Cala requests no Google Calendar API scope.

Cala uses Google Tasks data to provide the Tasks feature and the diagnostics described above to investigate issues. We do not sell Google user data or use it for advertising. Cala’s use and transfer of information received from Google APIs will adhere to the [Google API Services User Data Policy](https://developers.google.com/terms/api-services-user-data-policy), including the Limited Use requirements.

## Other connections

- **Updates.** Cala checks GitHub automatically by default. Update requests include your Cala version and can follow HTTPS redirects. Automatic installation is off by default. Before installing, Cala verifies the signed update list and the download’s size and checksum. You can change these settings or check manually in **Settings → Help and diagnostics**.
- **Mail.** Cala signs in to Gmail, iCloud Mail or Yahoo Mail over an encrypted IMAP connection with your app password. It syncs recent mail and sends actions such as archiving to your provider. It saves the password in your Mac’s Keychain and caches messages locally. By default, opening a message can load external images and let the sender know you opened it. You can turn this off in Mail settings. Setup and webmail links open the provider’s website. Gmail links can include your account email.
- **Projects.** Cala can use your GitHub CLI sign-in to read repositories, pull requests and checks. It uses tokens saved in your Mac’s Keychain to read Vercel teams and deployments and Sentry organizations, projects and issues. To find a preview, it can send a GitHub commit ID to Vercel. It may query your organization’s regional Sentry server. These checks run while Projects is active or when you open a provider’s settings. Project links open the destination you select.
- **Claude and Codex usage.** Cala reads local quota data, including usage records from Codex session files, and saves quota history on your Mac. It can query Anthropic with your Claude Code access token or ask your installed Codex tool for usage. If the tool is missing or reset details are incomplete, Cala can contact chatgpt.com with your access token and account ID. Outside scheduled checks, Cala can ask Claude Code to send a short prompt to renew an expired session, which can use some quota. If you confirm a Codex reset, Cala uses the installed tool. Claude resets open on claude.ai.
- **Docker and local servers.** Cala talks to the container engine through a local socket. If you choose **Sign in to Docker Hub**, it opens the Docker login command in Terminal. Opening a server or a published container port opens its address in your browser.

## Website analytics and downloads

Vercel hosts the website. When analytics are enabled, the site sends page views and Download clicks through its own `/ingest` proxy to PostHog in the United States. Events include the page URL, the referring page when available, and details such as browser, operating system and screen size. Download clicks also include the site language and the button’s location on the page.

PostHog keeps its analytics identifiers in memory and uses no analytics cookies. Session recording and automatic capture of interactions are off. The site remembers your language, theme and demo tray preferences in your browser’s local storage.

GitHub hosts the app downloads. The [GitHub Privacy Statement](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement) applies when you visit GitHub or download from it.

## Your rights

Depending on where you live, you may have the right to access, correct, delete, or receive a copy of your personal data, or to object to or restrict its use. Email [hello@pandatrack.app](mailto:hello@pandatrack.app) to make a request about data we hold. You can manage app permissions and connected accounts on your Mac.

## Children

Cala and its website are intended for a general audience. We do not knowingly collect personal data from children under 13. If you believe a child sent us personal data, email us so we can remove it.

## Changes

We’ll post changes to this policy here and update the effective date.
