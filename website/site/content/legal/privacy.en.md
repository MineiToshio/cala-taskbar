# Privacy Policy

Effective 28 December 2026.

PandaTrack is the data controller for the Cala app and website. Contact us at [hello@pandatrack.app](mailto:hello@pandatrack.app).

## What stays on your Mac

The Cala app has no usage analytics. It stores your settings on your Mac and processes window information, window previews, system readings and disk readings locally. Cala uses macOS Location permission to show nearby Wi-Fi network names and, by default when Weather is enabled, to get an approximate location for the forecast. You can use Cala to join a Wi-Fi network or connect a paired Bluetooth device.

## Problem and crash reports

If your copy of Cala supports sending, you can use **Report a problem** to send a report yourself. You can preview your message, optional contact email and any technical details you choose to include. Cala sends your message and optional contact email as you write them. We use reports to investigate problems and your email to reply. If sending is unavailable, you can copy the report and share it yourself.

Reports share only selected technical details. These can include information about Cala, macOS and your Mac, permission status, selected settings and recent structured activity. A problem report includes these details by default, and you can omit them before sending.

After a crash, Cala asks before sending a report when it next opens. This default is called **Ask me**. You can review the report, send it or decline. In **Settings → Help and diagnostics → Advanced options**, under **If Cala quits on its own**, choose **Send without asking** to send future crash reports automatically, or **Never send** to turn crash reporting off. Crash reports include a summary with selected crash details and recent structured activity. If you send a crash report yourself, you can add a message and an optional contact email.

Cala sends crash and problem reports only to Sentry. The technical details exclude Google Tasks and Google Calendar data, including IDs, titles and account information.

## Google Tasks and calendar

To connect Tasks, sign in with Google in your browser. Google returns an authorization code to Cala on your Mac. Cala requests sign-in and email access (`openid` and `email`) to identify your account, and read/write access to all your Google Tasks (`https://www.googleapis.com/auth/tasks`). This lets you create lists and add, edit, reorder, complete or delete tasks.

Over HTTPS, Cala fetches list names and IDs, reads titles, notes, due dates and completion status for tasks in your chosen lists, and sends your edits to Google. It syncs while Tasks is active and fetches recently completed tasks when you open that section. You can open a task in your browser.

Cala holds task lists, tasks and the temporary access token in memory. It saves your email and list selections in local settings and keeps the refresh token in your Mac’s Keychain to renew access.

To disconnect, choose **Settings → Integrations → Tasks → Disconnect**. Cala clears the account and list selections, attempts to delete the Keychain token, and asks Google to revoke access if the refresh token is in memory. Your tasks stay in Google Tasks. To revoke access yourself, select Cala in [your Google Account’s linked apps](https://myaccount.google.com/linkedapps), review its access and remove it. Disconnecting does not erase earlier diagnostic logs or reports. You can email us to request deletion of a report you sent.

Calendar uses a separate macOS permission. With full calendar access, Cala uses EventKit to read events from calendars on your Mac, including Google calendars you have added to macOS. You can choose which calendars appear in Cala. Cala shows titles, times and locations and looks for meeting links in event URLs, locations and notes. **Join** opens the meeting link. You can edit events in Calendar or withdraw Cala’s permission in macOS System Settings. Cala requests no Google Calendar API scope.

Cala uses Google Tasks data to manage your tasks. We do not sell Google user data or use it for advertising. Cala’s use and transfer of information received from Google APIs will adhere to the [Google API Services User Data Policy](https://developers.google.com/terms/api-services-user-data-policy), including the Limited Use requirements.

## Other connections

- **Updates.** Cala checks GitHub for updates automatically by default and downloads updates from GitHub. Requests include your Cala version and can follow HTTPS redirects. Automatic installation is off by default. Before installing, Cala verifies the signed update list and the download’s size and checksum. You can change these settings or check manually in **Settings → Help and diagnostics**.
- **Mail.** If you connect Gmail, iCloud Mail or Yahoo Mail, Cala signs in over an encrypted IMAP connection with your app password. It syncs recent mail and sends actions such as archiving to your provider. It saves the password in your Mac’s Keychain and caches messages locally. By default, opening a message can load external images and let the sender know you opened it. You can turn this off in Mail settings. Setup and webmail links open the provider’s website. Gmail links can include your account email.
- **Projects.** While Projects is active, Cala can use your GitHub CLI sign-in to read repositories, pull requests and checks. It uses tokens saved in your Mac’s Keychain to read Vercel teams and deployments and Sentry organizations, projects and issues. To find a preview, it can send a GitHub commit ID to Vercel. Sentry queries may use your organization’s regional server. Opening a provider’s settings can also trigger a check. Links to checks and previews open in your browser.
- **Neon.** Cala uses your neonctl session for read-only access to Neon usage. It never saves your key or sends usage data to the developer.
- **Claude and Codex usage.** When usage checks are active, Cala reads local quota data, including Codex session records, and saves quota history on your Mac. It can query Anthropic with your Claude Code access token or ask your installed Codex tool for usage. If the tool is missing or reset details are incomplete, Cala can contact chatgpt.com with your access token and account ID. When your Claude Code session is about to expire or has expired, Cala may start Claude Code in the background to renew it. This sends the one-word message “ok” to Claude’s Haiku model, with no tools, and can use a little of your plan. If the session stays expired, the Claude row hides until Claude Code renews it. To stop Claude checks and this renewal, turn off Claude in **Settings → Integrations → Claude & Codex**. If you confirm a Codex reset, Cala uses the installed tool. Claude resets open on claude.ai.
- **YouTube Music.** The player inside Cala is optional. When you use it, Cala opens YouTube Music in a web view inside the app, where you sign in with Google. Requests go to Google and YouTube, which receive what a browser would send, such as your IP address. [Google’s Privacy Policy](https://policies.google.com/privacy) applies. Cala uses that sign-in to show your library, playlists, liked songs and queue, and to send what you choose to do, such as playing or liking a song. The sign-in is saved on your Mac in Cala’s own web data, separate from your browsers. While Music is in the bar or More and **Keep player ready** is on (the default), Cala loads YouTube Music in the background at startup once you have signed in, even if you don’t open the player. With it off, Cala loads it when you open or use the player and keeps it loaded until you turn the player off, hide Music or quit Cala. You can change **Keep player ready** or turn off **YouTube Music (Cala)** in **Settings → Tray → Music**. Turning the player off does not sign you out. To delete the sign-in, use **Sign out of YouTube Music** there. Uninstalling Cala removes it too. Separately, with your permission, Cala can read what is playing in a YouTube Music tab in Chrome or Brave and control it. **YouTube Music (Chrome / Brave)** turns that off.
- **Weather.** While Weather is enabled, Cala sends Open-Meteo coordinates rounded to two decimals for the forecast. If you search for a city, Cala sends the search text and app language to Open-Meteo. Open-Meteo receives your IP address with these requests. Its [terms and privacy notice](https://open-meteo.com/en/terms#privacy) say it may log IP addresses and coordinates and deletes the free API’s server logs after 90 days. In the default **Automatic (this Mac)** mode, Cala requests your approximate location periodically and when your Mac wakes. It sends only rounded coordinates to Apple’s geocoding service to identify the city. Cala saves the latest rounded location and any city you choose on your Mac. You can switch to **Choose a city** in Weather settings.
- **Docker and local servers.** Cala talks to the container engine through a local socket. If you choose **Sign in to Docker Hub**, it opens the Docker login command in Terminal. Opening a server or a published container port opens its address in your browser.

## Website analytics and downloads

Vercel hosts the website. When analytics are enabled, the site sends page views and Download clicks through its own `/ingest` proxy to PostHog in the United States. Events include the page URL, the referring page when available, and a random identifier for the current page visit. Download clicks also include the site language and the button’s location on the page.

PostHog keeps its analytics identifiers in memory and uses no analytics cookies. It does not create profiles for anonymous visitors. Session recording and automatic capture of interactions are off. The site remembers your language, theme and demo tray preferences in your browser’s local storage.

GitHub hosts the app downloads. The [GitHub Privacy Statement](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement) applies when you visit GitHub or download from it.

## Your rights

Depending on where you live, you may have the right to access, correct, delete, or receive a copy of your personal data, or to object to or restrict its use. Email [hello@pandatrack.app](mailto:hello@pandatrack.app) to make a request about data we hold. You can manage app permissions and connected accounts on your Mac.

## Children

Cala and its website are intended for a general audience. We do not knowingly collect personal data from children under 13. If you believe a child sent us personal data, email us so we can remove it.

## Changes

We’ll post changes to this policy here and update the effective date.
