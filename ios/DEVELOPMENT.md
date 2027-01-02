# Warmbly iOS — local development guide

This is the end-to-end guide for running the iOS app against a local backend. If you already have the native dev stack running, skip to [First run](#first-run).

## Prerequisites

- Xcode 26 or newer. The project targets iOS 26 and uses the folder-synchronized project format, so any `.swift` file added under `ios/Warmbly/` is compiled automatically. You never edit the `.pbxproj` to add files.
- The repo's dev stack running natively (below). The Go services and frontends run on the host; only the backing infrastructure runs in Docker.

## Step 1: start the backend stack

From the repo root, in separate terminals (leave them running):

```
make infra        # postgres, redis, nats, mailpit in Docker. Run once.
make backend      # the API on :8080 (applies migrations on boot)
make realtime     # the Phoenix websocket service on :4000 (live updates + presence)
make seed         # one-shot: loads fixtures and dev users. Safe to re-run.
```

`make realtime` is optional but recommended: without it the app still works, but lists won't update live and presence is empty. It needs the Elixir toolchain on the host. `make run` is a shortcut that runs backend + consumer + worker in one terminal if you'd rather not manage three.

Local service map:

| Service | URL | Notes |
| --- | --- | --- |
| Backend API | `http://localhost:8080` | the app calls `<origin>/v1` |
| Realtime (Phoenix) | `ws://localhost:4000/socket/websocket` | fetched automatically via `POST /v1/getaway` |
| Mailpit (dev email) | `http://localhost:18025` | where login OTP codes land (offset from the usual 8025) |

## Step 2: run the app

1. Open `ios/Warmbly.xcodeproj` in Xcode.
2. Pick the **Warmbly** scheme and an iOS 26 simulator.
3. Run (Cmd-R).

Every build starts on Warmbly Cloud, so open the gear on the sign-in screen once and pick **Local development**; the choice persists. `Info.plist` allows local (non-HTTPS) networking via `NSAllowsLocalNetworking`, so no ATS changes are needed.

## First run

The app opens on the sign-in screen, which lists the ways in the server offers (Apple, Google, single sign-on, a passkey, email) and marks the last one used on this device. The gear button (top-right on sign-in) opens the **Server** sheet, which offers three choices:

- **Warmbly Cloud**: the default, `https://api.warmbly.com`.
- **Self-hosted**: the API address you type. The app appends `/v1` itself and adds `https://` when the scheme is missing (`http://` for localhost and LAN addresses). See [Pointing at another host](#pointing-at-another-host-staging-self-hosted) for what the sheet accepts.
- **Local development** (debug builds): `http://localhost:8080`, with the dev bypass token `warmbly-local-turnstile-bypass`, because the simulator can't use App Attest.

The sheet reads the server's public `GET /v1/auth/config` and reports whether it answers. A self-hosted server that asks for a captcha but takes no App Attest proof (`app_attest` false) is marked "Email sign-in off". The app never renders Turnstile. Sign-in by emailed code or password there needs `APP_ATTEST_APP_IDS` on the server, or a dev backend's bypass token under **Advanced**. The available Apple, Google and passkey options depend on the server and the app's associated domains.

Then sign in with a seeded account:

| Email | Password | Workspace flavor |
| --- | --- | --- |
| `dev@warmbly.com` | `password123` | baseline (has mailboxes, campaigns, warmup data) |
| `alex@acme.test` | `password123` | free tier |
| `beth@beta.test` | `password123` | pro |
| `gus@gamma.test` | `password123` | dedicated worker |

**Continue with email** sends a 6-digit code (`POST /v1/auth/email/start`, then `/v1/auth/email/verify`), and the code alone signs in. A server whose `GET /v1/auth/config` doesn't offer it goes to the password step instead.

**Use a password** on the same step is two-step by design:

1. Enter email + password → the backend emails a **6-digit code**.
2. Open Mailpit at `http://localhost:18025`, find the newest message, and enter the code.

After login the app resolves your workspace (auto-selects if you have exactly one, otherwise shows a picker), then lands on the tab bar. You can also register a brand-new account from the app, either from the emailed code when the address has no account or with a password, and the code is in Mailpit too. A brand-new account goes through a short onboarding questionnaire (name and workspace name, how you found us, optional role and team size) before entering the app. The workspace takes the device's time zone.

### Social sign-in (Apple / Google)

The sign-in screen shows native **Continue with Apple** and **Continue with Google** buttons based on what the connected backend advertises at `GET /v1/auth/providers`:

- **Apple** — enabled whenever the backend has an expected bundle ID (`APPLE_IOS_BUNDLE_ID`, default `com.warmbly.app`). The app sends the Apple identity token to `POST /v1/auth/apple`, which verifies it against Apple's public keys. Trying it end-to-end needs a signed build and a simulator/device signed into an Apple ID.
- **Google** — with `GOOGLE_IOS_CLIENT_ID` set (an iOS OAuth client ID from Google Cloud Console), the app runs the OAuth ceremony in an in-app browser with PKCE, exchanges the code on device (iOS clients have no secret), and sends the ID token to `POST /v1/auth/google`. Without it, when `GET /v1/auth/config` lists `google` and its `app_url` is a host the app is associated with (`AppConfig.associatedWebHosts`, today `app.warmbly.com`), the app runs the website's own Google sign-in instead: `POST /v1/auth/google/begin`, the returned URL in an in-app browser, the backend callback's redirect to `https://app.warmbly.com/auth/sso?code=` caught by the browser session, and `POST /v1/auth/sso/exchange` with the code and the binding from begin. Otherwise the button is hidden.

First-time social sign-ins auto-provision the user, workspace, and trial server-side; there is no OTP step because the provider identity is already verified. An Apple or Google sign-in on an address that already has a password asks for that password once (`POST /v1/auth/sso/link`) before the identity is linked.

### Saved passwords and passkeys

The entitlement `webcredentials:app.warmbly.com` and the dashboard's `/.well-known/apple-app-site-association` (in `web/public`) let iOS AutoFill offer passwords saved for the dashboard on the email and password fields, and save new ones there. The App ID needs the Associated Domains capability; automatic signing with `-allowProvisioningUpdates` enables it. A domain change takes effect after Apple's CDN refetches the file, so a fresh install picks it up first. Self-hosted dashboards are not associated with the App Store build.

`Features/Security/PasskeyCeremony.swift` uses AuthenticationServices for platform credentials and security keys. Registration, sign-in and recent sign-in each use the server's own WebAuthn challenge. The relying party must match an associated domain. For Warmbly Cloud, check `WEBAUTHN_RP_ID=app.warmbly.com` and include `https://app.warmbly.com` in `WEBAUTHN_RP_ORIGINS`. Verify with a signed build on an enrolled device.

The sign-in screen accepts an invitation link and the password-reset screen accepts the emailed reset link. Both use the selected server. The reset confirmation uses the `reset_password_confirm` App Attest action. Signed-in users can also open **Invitations** to review invitations for their account.

### Confirming a recent sign-in

When an action needs a recent sign-in, the **Confirm it's you** sheet (`Features/Auth/ReauthSheet.swift`) reads `GET /v1/auth/reauth/methods`. A linked Apple or Google identity uses a single-use nonce from `POST /v1/auth/reauth/native/begin` and sends the ID token to `POST /v1/auth/reauth/native`. A password or authenticator code goes to `POST /v1/auth/reauth`.

Passkey confirmation uses the `begin` and `finish` calls under `/v1/auth/reauth/passkey`. Single sign-on uses the corresponding calls under `/v1/auth/reauth/sso`, with a system authorization sheet and a bound return to `/reauth/complete`. The app offers these methods only on supported hosts. When no method is available, the sheet asks the user to sign out and back in.

### Remembering this device

After a password sign-in, the emailed-code screen offers **Remember this device for 30 days**, off until chosen. The server then issues a token that skips the emailed code for that address on that server. It never skips the password, an authenticator code or the server's own checks. `Core/Storage/TrustedDeviceStore.swift` keeps it in this device's Keychain only (never synced, restored from a backup or moved to another device), offers it back only to the exact server and address it was issued for, and drops it after the server's 30-day window, which use does not extend. The server decides whether to issue one at all.

Signing out sends the account's remembered tokens for that server to `POST /v1/auth/logout` so the server forgets them too, and a password change or signing out everywhere clears them on the device. Confirming a code with the option off forgets any token kept for that address. These tokens are separate from the APNs device token used for push.

The app now keeps an API base path's case when it matches a server, so after this update a self-hosted address with an uppercase path may ask for the emailed code once more.

## Pointing at another host (staging, self-hosted)

The server is an in-app runtime setting, not a build-time constant, so one binary serves everyone: the hosted SaaS, a self-hosted instance, or a local stack. Users switch hosts from the Server sheet on the sign-in screen; nobody rebuilds the app to reach their own infrastructure.

- Every build defaults the origin to Warmbly Cloud (`https://api.warmbly.com`), so ordinary customers just log in and never open the setting.
- Pick **Local development** for the native dev stack, or **Self-hosted** for any other origin (a staging box, a self-hosted instance); the choice persists in `UserDefaults`.
- `AppConfig` checks the address before the sheet saves it and before the session uses it. It takes `https://` with a host, an optional port and an optional base path, kept with its case because a server may serve paths that differ only in case. Plain `http://` works only for addresses App Transport Security treats as local networking (an unqualified name, a `.local` name or an IP literal). A user name or password, a query or a fragment is refused with a message saying what to remove. A stored address an older build accepted that fails these checks opens the sheet on **Self-hosted** so it can be fixed, and nothing is sent until it is.
- The **Advanced** realtime host (a host and port only, with no path) and the dev bypass token belong to the server they were saved for and are read only while that server is selected, so a newly chosen server never receives them. Choosing Warmbly Cloud clears both.

## Links, provider returns and notifications

### Universal links

`Warmbly/Warmbly.entitlements` lists `applinks:app.warmbly.com` beside `webcredentials:app.warmbly.com`. The dashboard serves `web/public/.well-known/apple-app-site-association` for the app id `P729W6X33F.com.warmbly.app`, and its `applinks` entries open these links in the app:

| Link | Opens |
| --- | --- |
| `/oauth/authorize?client_id=…` | The app consent review |
| `/cli?code=…` | The CLI and AI agent sign-in review |
| `/slack/link?code=…`, `/app/slack/link?code=…` | Linking a Slack account |
| `/app?agent_session=…` | A Remie conversation opened from Slack |
| `/app/integrations/apps/…` | A shared community app listing |
| `/invite?token=…`, `/auth/login?invite=…`, `/auth/register?invite=…` | A workspace invitation |
| `/auth/reset-password/confirm#session=…` | A password reset |

Every other dashboard path stays in the browser. To ship a change, deploy the dashboard so the file is served over HTTPS at `https://app.warmbly.com/.well-known/apple-app-site-association` as `application/json` with no redirect, then install a fresh build, because iOS fetches the file through Apple's CDN and caches it. Keep the `webcredentials` entry when editing the file. A fork with its own team or bundle id changes the app id there and in the entitlement.

The app reads a link (`Features/Navigation/AppRoute.swift`) only when its origin is the selected server's dashboard: `app.warmbly.com` while the app is set to Warmbly Cloud, or the `app_url` that `GET /v1/auth/config` publishes, matched on scheme, host, port and base path. A link for another server explains that it belongs elsewhere, and the app never switches servers from a link. A link for another workspace asks before switching, and checkout or renewal pages open read-only billing. Opening a link never approves, installs, sends or charges anything by itself. Each review screen asks for its own confirmation.

iOS opens universal links only for associated domains, so a link on a self-hosted dashboard opens in the browser. Inside the app, a self-hosted server's links still open from the notifications list, and these screens take a pasted link from the same server:

- **Integrations > Open an app link** takes a community app link or its link name, including a published listing that is not in the directory. Viewing it installs and approves nothing.
- The app consent and CLI sign-in reviews take a pasted `/oauth/authorize` or `/cli` link from the same server.
- Invitations and password resets take their emailed links on the sign-in screen.

The consent and CLI reviews read the request again under the account and workspace on screen, and approve only after an explicit confirmation. A client view member or a member restricted to selected resources cannot approve. A CLI link carries exactly one code (eight characters from the CLI alphabet, with dashes, spaces and either case accepted) and nothing else, and approving it needs the owner or **Manage API keys** in the chosen workspace. A Slack link needs the 43-character code Slack's button carries. When the outcome of an approval is unknown, the screen checks the request again before offering anything else.

### Provider returns

A first mailbox sign-in returns on `warmbly://email-oauth` and works against any server. Mailbox reauthorization, administrator grants, integration sign-in and the Slack account check (`Features/Mailboxes/WorkspaceOAuth.swift`) return through the dashboard's relay when the server's `app_url` is an associated host. Otherwise they need `native_oauth_return` from `GET /v1/auth/config`, which a server reports once it has a dashboard origin (set `APP_URL` on a self-host). The app then starts with `?return=native` and receives the result on `warmbly://email-oauth` or `warmbly://integration-oauth`. A server without either says so, and the app does not start the flow. After an upgrade or a configuration change, reopen the screen to check again.

GraphKit approvals for mailboxes and social accounts return a `session_id` from newer servers. When the browser sheet closes without a return the app trusts, the app asks whether the approval went through and then completes the link with that id, so this also works against a self-hosted server. Linking mailboxes sends the person's **Add new mailboxes automatically** choice as `auto_add`, which applies only to a new connection. An older server without `session_id` completes only through an associated dashboard.

### Push notifications

`aps-environment` in the entitlement is `development` for Xcode builds. App Store and TestFlight signing uses the production APNs environment, so a server's `APNS_*` settings must match the build it sends to. The APNs device token is registered for the signed-in account and is unrelated to a remembered sign-in.

Newer servers add `user_id` and, when known, `organization_id` beside `aps`. A digest carries the link and workspace of its last item. The app opens a tapped notification only for the account it names, in the workspace it names, and asks before switching workspaces. A digest, or a push from an older server that names no account, opens the notifications list, where each row names its own workspace. While the app is open, a push only updates the icon badge, and only for the signed-in account.

### On-device drafts

Unsaved editor drafts, such as a form design in progress, are stored under Application Support, filed by server, account, workspace and record, kept out of device backups and protected while the device is locked. Signing out removes that account's drafts.

A new campaign is saved once under a fixed `Idempotency-Key`. The server keeps a key for 24 hours and the app reuses it for 20, so a retry inside that window cannot create a second campaign. The lists chosen in the wizard belong to that saved request, even if the person changes them afterwards. They are linked with `initial_segment_ids`, and the app never resends the create only to finish linking. When the server refuses the link (an older server, or a draft that changed), the draft is kept and the person reviews and links its lists from the campaign.

## Running on a physical device

1. On the connection screen, set the server origin to your Mac's LAN address, e.g. `http://192.168.1.20:8080` (find it with `ipconfig getifaddr en0`).
2. Make sure `make backend` is reachable on the LAN. It binds `0.0.0.0:8080` by default, so it usually is; check any host firewall.
3. Realtime is auto-derived from the backend's `WEBSOCKET_URL`, which points at `:4000`. If you run on a device, start the backend with `PUBLIC_HOST=<your-lan-ip>` (or the equivalent) so the socket URL the backend hands back is reachable from the phone, not `localhost`.

## Verifying realtime works

Live updates and presence are a core behavior, so it's worth confirming:

- The **More** tab shows a connection status row: emerald pulsing "Live" when the socket is connected, amber "Connecting", red "Offline".
- Open the same workspace in the web dashboard (`make web`) and in the app. Editing a contact or starting a campaign in one should refresh the other's list within a second, and you should see each other's presence avatars on shared records.
- If it stays amber/red: confirm `make realtime` is running and its `/health` responds (`curl http://localhost:4000/health`), and that the backend's `WEBSOCKET_URL` resolves from the device/simulator.

## Making changes to the app

Because there is no iOS SDK on CI-less machines, the fast local signal for Swift changes is a syntax parse (it won't typecheck against UIKit/SwiftUI, but it catches structural errors):

```
cd ios && find Warmbly -name '*.swift' -print0 | xargs -0 swiftc -parse
```

A real typecheck happens when you build in Xcode.

## Layout on iPad, iPhone Duo and landscape

One layout adapts to the window rather than to the device (`DesignSystem/AdaptiveLayout.swift`), so Split View, Stage Manager, rotation and folding all land on the same rules:

- **The tab bar goes where the system would put its own** (`ShellLayout.resolve`, read from the `verticalBarEdge` trait). On the iPhone Duo cover screen, and unfolded in landscape, the system keeps a strip down one side for the Dynamic Island, the status bar and its toolbars, and the tab bar (`WTabRail`) sits at the bottom of that strip with the round action above it. The strip is already safe area, so this costs the content no width. On the cover screen the bar steps aside when a screen hides it (an open thread, whose own toolbar the system then moves into the strip); unfolded, only the keyboard hides it. Unfolded in portrait the bars are horizontal again, and the app uses the bottom bar (`WTabBar`), kept at phone width.
- **iPad windows 900pt and wider** get Warmbly's own sidebar (`AppSidebar`) as a first column, built from the drawers' parts so it reads as the same app: the workspace switcher at the top, then Home, Inbox, Campaigns and Contacts, Sales (Deals, Tasks, Meetings) and Workspace (Workspace tools, Mailboxes, Analytics, Templates, Members, Activity), with Ask Remie and the account (which opens Settings) at its foot. Every page the settings hub links to on iPhone is a page of its own here, without a close button (`isSidebarDestination`), so beside the sidebar Settings drops its workspace tiles and holds only settings. The button beside the workspace name, or Control-Command-S, hides the sidebar (remembered under `ipad_sidebar_hidden`); the bottom bar then shows a sidebar button to bring it back. Narrower iPad windows use the bottom bar. Beside the sidebar there is no round bar action, so Compose sits in the Inbox header like Mail's and Command-J opens Remie's page. A list tab's own drawer pins as a further column only when the content is wide enough without the sidebar, and a detail shown beside its list never hides the bar.
- **Pages lay out for the room they have.** At 720pt of content (`SplitMetrics.detailMinContentWidth`, measured by each page so it holds with the sidebar hidden) a page switches from its phone column to a wide layout: Settings splits into a list of its pages and the open page, like the iPad Settings app; Mailboxes, Templates and Activity show the open item beside the list, like Inbox; Deals and Tasks become boards with a column per stage or due group (drag a deal between stages); Meetings puts the agenda beside the next call and its counts; Members becomes a grid of cards; Analytics becomes a two-column dashboard. Below 720pt every page is the phone layout. On iPad these pages sit on the same white canvas as Inbox and Home, with hairline-edged cards and leading titles (`SurfaceStyle`); the grey grouped look with white cards is kept for iPhone, where they open as covers.
- **Every other window**, including an iPhone held sideways, keeps the floating bar at the bottom like other iPhone apps. Command-1 to Command-5 switch tabs, Command-N runs the round action (or composes, on iPad) and Command-J asks Remie on a hardware keyboard.
- **Inbox, Campaigns and Contacts** (`ListDetailShell`) show the open item beside the list once there is 720pt of content, and pin the drawer open as a first column past 1180pt. Without a pinned drawer the list ends at the middle of the window, so on the unfolded iPhone Duo the list and the open conversation each sit on their own half of the fold. Whatever is open moves between the stack and the detail column when the window changes size; the move rebuilds it, so a page pushed inside it and unsaved edits there start over, while an instant reply keeps its undo.
- **Pages** (settings, analytics, CRM lists, mailboxes) keep their content at a reading width (`readableMargins`), and Home becomes a two-column dashboard past 840pt.
- Backgrounds run under the Duo's side strip and content stays clear of it, through the safe area.

The Duo simulator boots folded, and only Device Hub opens it. The cover screen is the simulator's own display: `xcrun simctl io <udid> enumerate` lists both screens, and `screenshot --display=<id>` captures the 1398px-wide one. To see the unfolded Duo from a script, launch on an iPad with `WARMBLY_DEBUG_FRAME=951x669 WARMBLY_DEBUG_BARS=trailing` for landscape or `WARMBLY_DEBUG_FRAME=669x951 WARMBLY_DEBUG_BARS=bottom` for portrait (below).

### Scripted simulator runs

Debug builds read launch environment variables so a script can open the app signed in on a given tab without tapping through sign-in (both are compiled out of Release builds):

- `WARMBLY_DEBUG_TOKEN`: the JSON body returned by `POST /v1/auth/login/confirm`. It is written to the Keychain on launch, and the push permission prompt is skipped.
- `WARMBLY_DEBUG_TAB`: `home`, `inbox`, `campaigns`, `contacts` or `more`, and on iPad also the sidebar pages `deals`, `tasks`, `meetings`, `mailboxes`, `analytics`, `templates`, `team`, `activity`, `tools` or `assistant`.
- `WARMBLY_DEBUG_HOME`: the Home hero style to render, `immersive` (the default), `card` or `fade`.
- `WARMBLY_DEBUG_SCROLL`: opens Home, the settings hub, a settings page or Analytics scrolled to the `center` or `bottom`, for screenshots below the hero.
- `WARMBLY_DEBUG_THREAD`: with `WARMBLY_DEBUG_TAB=inbox`, `1` opens the newest conversation once the list loads `end` also scrolls it to the bottom, where an inbox agent's drafted reply sits, and `edit` opens that draft in the reply composer.
- `WARMBLY_DEBUG_DRAWER`: `1` opens the drawer on launch (Inbox, Campaigns or Contacts, whichever tab is open, or Deals, Tasks and Meetings when one is opened from settings).
- `WARMBLY_DEBUG_CAMPAIGN`: with `WARMBLY_DEBUG_TAB=campaigns`, opens the campaign whose name contains the value (the first campaign when nothing matches).
- `WARMBLY_DEBUG_CONTACT`: with `WARMBLY_DEBUG_TAB=contacts`, opens the contact whose name or address contains the value. `WARMBLY_DEBUG_SORT` sets the contacts sort by its API name (`first_name`, `created_at`, ...).
- `WARMBLY_DEBUG_SETTINGS`: with `WARMBLY_DEBUG_TAB=more`, opens a settings page (`profile`, `notifications`, `security`, `billing`, `team`, `templates` or `activity`) or a full-screen view (`analytics`, `mailboxes`, `deals`, `tasks`, `meetings` or `tools`). `WARMBLY_DEBUG_NOTIFICATIONS=preferences` opens the notifications page on its preferences. `WARMBLY_DEBUG_ANALYTICS` picks the analytics page (`overview`, `deliverability`, `warmup` or `accounts`), and `WARMBLY_DEBUG_ANALYTICS_ACCOUNT=1` then opens a mailbox's health. `WARMBLY_DEBUG_TEMPLATE=1` opens the first template and `WARMBLY_DEBUG_AUDIT_ENTRY=1` the newest activity entry. With `mailboxes`, `WARMBLY_DEBUG_CONNECT` opens the add-a-mailbox flow on a step (`provider`, `google`, `twostep`, `apppassword`, `appconnect`, `account`, `imap`, `smtp`, `grants`, `users`, `vendors`, `vendorkey`, `vendormailboxes`, `file`, `filereview` or `running`); every step past `provider` uses sample data, including an admin grant, a vendor catalog and a file preview, and `home` opens the first step with that data.
- `WARMBLY_DEBUG_LINK`: opens a dashboard link as a tap on it would, for example `http://localhost:5173/cli?code=ABCD-EFGH`. The address has to be the selected server's dashboard.
- `WARMBLY_DEBUG_PHASE`: opens a screen from before the app, leaving the stored session alone: `launching` holds the splash, `signedout` shows sign-in, `onboarding` the first-run questions and `workspace` the create-a-workspace step. With `signedout`, `WARMBLY_DEBUG_AUTH` opens a later sign-in step (`signup`, `address`, `password`, `verify`, `emailcode`, `noaccount`, `twofa`, `newpassword`, `link` or `reset`), or `server` to open the Server sheet; with `onboarding`, `WARMBLY_DEBUG_ONBOARDING` opens `referral`, `role` or `team`.
- `WARMBLY_DEBUG_ASSISTANT`: opens Remie on launch. `1` opens it empty, any other text is sent as the first message, and `demo` or `demo-approval` plays a scripted run (tool steps, a streamed answer and, for the second, an approval card) without calling the AI provider, which the local stack does not configure.
- `WARMBLY_DEBUG_FRAME`: renders the app in a window of `<width>x<height>` points, scaled to fit, so an iPad simulator can show another device's layout. `951x669` is an unfolded iPhone Duo, `1376x1032` a 13-inch iPad in landscape. It sets the size only: safe-area insets and full-screen covers still come from the host, so check those on the target simulator.
- `WARMBLY_DEBUG_BARS`: places the tab bar as another device would, for a `WARMBLY_DEBUG_FRAME` run: `bottom`, `sidebar` (the iPad sidebar), or `leading`/`trailing` (the Duo side strip; a host without one has the content give up the rail's width instead).

`simctl` forwards variables prefixed with `SIMCTL_CHILD_`:

```
SIMCTL_CHILD_WARMBLY_DEBUG_TOKEN="$(cat token.json)" SIMCTL_CHILD_WARMBLY_DEBUG_TAB=inbox \
  xcrun simctl launch booted com.warmbly.app
xcrun simctl io booted screenshot inbox.png
``` Conventions to keep the code consistent:

- New Codable models declare explicit `CodingKeys` (the decoder does not convert snake_case) and copy the Go json tags exactly. Prefer optional fields so a missing key never fails a whole screen.
- Reach the app graph with `@Environment(AppEnvironment.self) private var env` → `env.api` (the `/v1` client), `env.session`, `env.realtime`, `env.badges`.
- Every list: load with `.task`, reload on the matching `env.realtime.pulse(for:)`, and support `.refreshable`. Gate mutating actions with `env.session.can(.somePermission)`.
- Copy is sentence case, terse, and avoids em dashes.
- Style with the `WTheme` tokens and `DesignSystem/` primitives, never raw `.white`/`.black` or system grouped backgrounds: `WTheme.canvas`/`raised`/`fill` surfaces, `hairline`/`hairlineStrong` borders, `ink`/`inkSecondary`/`inkTertiary` text, `InkButtonStyle` for the primary action, `WFont.meta` for meta (`WFont.code` only for real code), sentence case everywhere (no uppercased labels). List tabs use `GlassHeaderBar` and drawers `DrawerWorkspaceHeader`. Settings pages sit on `WTheme.groupedPage` with `groupedCard` cards (`SettingsPage`, `SettingsSection`, and `coverCard` from `SettingsCoverKit.swift`); a list that needs swipe actions is an `.insetGrouped` `List` with `CoverSectionHeader` headers instead. Sky (`WTheme.accent`) is for data and live state, not chrome.

## Troubleshooting

| Symptom | Likely cause / fix |
| --- | --- |
| "Couldn't reach the server" | `make backend` not running, or wrong origin. Test `curl http://localhost:8080/health`. On a device, use the LAN IP, not `localhost`. |
| Login says the code is invalid/expired | The email session is 10 minutes and allows 3 attempts. Use the newest Mailpit message; start over if it expired. |
| No OTP email in Mailpit | Confirm `make infra` is up and the backend is sending to Mailpit's SMTP (`:11025`). Check the backend log for send errors. |
| Stuck on the workspace picker | Your account has 0 or several orgs. Create one or pick one; a fresh login always starts with no org selected and the app switches you in. |
| Lists never update live | Realtime not connected. See [Verifying realtime works](#verifying-realtime-works). |
| A screen is empty for a teammate account | Permission-gated. Some data (e.g. campaign analytics) is owner-only server-side; the app surfaces this rather than erroring. |
| Captcha error on login | The server verifies a captcha and got neither an App Attest proof nor a bypass token. In the simulator against a dev backend, set its `TURNSTILE_BYPASS_TOKEN` under Advanced; on a device, the server needs `APP_ATTEST_APP_IDS` naming the app (and `APP_ATTEST_ALLOW_DEVELOPMENT=true` for an Xcode build); a self-host can also run with `CAPTCHA_PROVIDER=none`. |
| "Couldn't verify this copy of the app" | The server refused the App Attest proof (`app_attest_failed`). A development-signed build needs `APP_ATTEST_ALLOW_DEVELOPMENT=true`, and `APP_ATTEST_APP_IDS` must name `<team id>.com.warmbly.app` for the team that signed it. |

## Releasing to TestFlight and the App Store

The app ships for iPhone and iPad (`TARGETED_DEVICE_FAMILY = "1,2"`). Every merge to `main` that touches `ios/` runs `.github/workflows/ios-release.yml` on a `macos-26` runner: it archives a Release build, signs it with cloud-managed certificates through an App Store Connect API key, and uploads it to TestFlight. The build number is the workflow's run number; the version is `MARKETING_VERSION` in the project. **Run workflow** on the Actions tab uploads a build without a merge. Promoting a build to the App Store stays a manual step in App Store Connect.

### One-time setup

In the Apple Developer portal and App Store Connect:

1. Under **Certificates, Identifiers & Profiles > Identifiers**, register the App ID `com.warmbly.app` with Push Notifications, Sign in with Apple and App Attest.
2. In App Store Connect, create the app (iOS, bundle id `com.warmbly.app`, SKU `warmbly-ios`).
3. Under **Users and Access > Integrations > App Store Connect API**, create a team key with the **Admin** role (cloud-managed signing creates certificates, which needs Admin). Download the `.p8` once and note the key id and the issuer id.
4. On the app's **TestFlight** tab, create an internal group and add your testers; new builds reach them automatically.

In GitHub, create an environment named `app-store` (**Settings > Environments**), limit its deployment branches to `main`, and add:

```sh
gh variable set APPLE_TEAM_ID --env app-store --body "<team id>"
gh secret set ASC_KEY_ID --env app-store --body "<key id>"
gh secret set ASC_ISSUER_ID --env app-store --body "<issuer id>"
base64 -i AuthKey_<key id>.p8 | gh secret set ASC_KEY_P8 --env app-store
```

Environment secrets never reach a pull request from a fork, and the job only runs in `warmbly/warmbly`. Delete the `.p8` from your machine once it is stored.

### Before the first submission

- **Review account.** Create an account for App Review on the production instance, then turn on **Skip emailed sign-in code** for it in the admin panel (or `warmblyctl user login-code-exempt`), so a reviewer can sign in with only the password. The review notes have to say how to reach it: **Continue with email**, then **Use a password**. Give them a workspace with sample mailboxes and campaigns, and put the credentials in the review notes.
- **App Attest.** The production backend must accept the App Store build: `APP_ATTEST_APP_IDS` defaults to `APPLE_TEAM_ID.APPLE_IOS_BUNDLE_ID`, so setting `APPLE_TEAM_ID` is enough.
- **Store listing.** iPhone screenshots (6.9-inch) and, because the app runs natively on iPad, iPad screenshots (13-inch), the privacy policy URL `https://warmbly.com/privacy/`, the support URL `https://warmbly.com/contact/`, and the App Privacy answers. Keep those answers in line with `Warmbly/PrivacyInfo.xcprivacy`, which declares email address, name, emails or text messages, other user content, photos or videos (images a person attaches), audio data (audio files a person picks, since the app records nothing and asks for no microphone access), contacts (the people a workspace stores), coarse location (the city the server works out from a sign-in's IP address), user ID, and device ID (the APNs token and App Attest key), each linked to the user, used for app functionality and not for tracking. Product interaction (the sign-up event the server records) is linked and used for analytics. It also declares the required-reason APIs it uses, user defaults and file timestamps. Recheck the manifest and the answers whenever a change collects something new.
- **AI permission.** `AIConsent` holds every request listed in its `routes` until the member allows AI, in a question that names the services from `GET /v1/ai/services`. A new call whose content reaches an AI service goes in that list. Say in the review notes that the question appears on first use and can be withdrawn in **Settings > Privacy and AI**.
- **Sign in with Apple.** The app sends Apple's authorization code with every Apple sign-in, and the backend revokes the sign-in after the account is deleted. That needs `APPLE_TEAM_ID`, `APPLE_KEY_ID` and `APPLE_KEY_SECRET` for a key enabled for the app's own App ID.
- **Billing.** The app shows the plan, usage and credits and sells nothing; it carries no purchase link, because plans are bought outside the App Store.

### Shipping a version

Bump `MARKETING_VERSION` in the project (Xcode: target > General > Version) in the change that starts the new version. Each merge after that is another build of the same version in TestFlight. When one is ready, attach it to a new version in App Store Connect and submit it for review.

A fork that wants its own build changes `PRODUCT_BUNDLE_IDENTIFIER`, registers that App ID, and sets up its own `app-store` environment; the job's repository check needs the fork's name too.

## Workspace tools and billing

On compact layouts use **More > Workspace tools**. In the iPad sidebar open **Workspace tools** directly. See the [mobile guide](../docs/content/docs/guides/mobile.mdx) for the campaign sequence editor, automation canvas and form designer.

Each editor works against the current API origin and the signed-in member's organization. A provider may require separate approval in its own system. Leave provider credentials in the corresponding sign-in flow.

Billing is read-only on mobile, including agency billing. The app can show plans, limits, usage and balances. Keep purchases, payment changes, subscriptions and automatic reload controls out of mobile flows. An operation that uses existing credits, such as a lead search, still follows the server's metering rules.
