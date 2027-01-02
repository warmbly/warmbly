# Warmbly iOS

Warmbly is a native SwiftUI app for iPhone and iPad. It connects to Warmbly Cloud or a self-hosted API. The [mobile guide](../docs/content/docs/guides/mobile.mdx) covers navigation and the touch editors.

The main tabs open Home, Inbox, Campaigns, Contacts and More according to the active membership. Inbox, Campaigns and Contacts can show a list and a detail view side by side. The [adaptive layout](DEVELOPMENT.md#layout-on-ipad-iphone-duo-and-landscape) also supports the iPhone Duo side strip and a collapsible iPad sidebar.

- Open **More > Workspace tools** on a phone, or **Workspace tools** in the iPad sidebar. Search across audience, sales, sending, analytics, integrations and administration.
- Open a campaign to edit its sequence, review leads and manage senders. Use the automation canvas or its step list to edit a flow. Forms have a field editor and a local preview.
- Changes use the active workspace and its permissions. A workspace switch starts a new navigation hierarchy. The inbox and record views use the same realtime service as the dashboard.

## Requirements

- Xcode 26 or newer (the project uses the folder-synchronized project format and an iOS 26 deployment target).
- A running backend. For local dev: `make infra`, `make backend`, and `make realtime` from the repo root (the realtime service powers live updates and presence; the app degrades gracefully without it).

## Running

1. Open `ios/Warmbly.xcodeproj` in Xcode.
2. Select the Warmbly scheme and an iOS 26 simulator, then run.
3. On the login screen, tap the gear and pick **Local development** (every build starts on Warmbly Cloud). That points the app at `http://localhost:8080` (it calls `<origin>/v1`) and fills in the captcha bypass token local backends accept, since the simulator can't use App Attest. On a physical device, choose **Self-hosted** and enter your Mac's LAN address instead.
4. Sign in with a seeded user (`make seed` creates `dev@warmbly.com` / `password123`) or register from the app. **Continue with email** needs only the emailed 6-digit code; **Use a password** asks for the password first (codes are visible in Mailpit at `http://localhost:18025` during local dev).

For a full local development walkthrough (running the stack, the first-run flow, physical devices, and troubleshooting), see [DEVELOPMENT.md](DEVELOPMENT.md).

## Releasing

Merges to `main` that touch `ios/` upload a build to TestFlight through `.github/workflows/ios-release.yml`; submitting a build to the App Store is a manual step in App Store Connect. Setup, secrets and the release checklist are in [DEVELOPMENT.md](DEVELOPMENT.md#releasing-to-testflight-and-the-app-store).

## Architecture

- `Warmbly/Core/Networking/APIClient.swift`: async client for the `/v1` API. Bearer auth, single-flight token refresh (refresh tokens are single-use server-side), one retry on 401, `Idempotency-Key` on mutating calls that need it.
- `Warmbly/Core/Session/SessionStore.swift`: login (emailed code, or password + OTP, with optional TOTP), registration, org selection. The active org is server-side session state, so the store re-POSTs `/organization/switch/:id` once per launch, mirroring the web's OrgGate.
- `Warmbly/Core/Realtime/`: a Phoenix Channels client speaking the V1 object-frame serializer (`vsn=1.0.0`) over `URLSessionWebSocketTask`, with 25s heartbeats, an 8s reply watchdog, resume via `last_seq`, and jittered reconnect backoff. `RealtimeService` maps events onto invalidation "pulses" that views observe, and tracks org presence.
- `Warmbly/DesignSystem/`: the marketing site's design language translated to native iOS. A clean canvas with hairline borders instead of shadows, near-black pill actions (`InkButtonStyle`, `OutlineButtonStyle`), medium-weight display type with tight tracking and the site's two-tone headings (`TwoToneTitle`), system-font meta text with tabular digits (`WFont.meta`; `WFont.code` only for real code), sentence-case section labels (`EyebrowLabel`), one Liquid Glass header for every list tab (`GlassHeaderBar`), one workspace header for every drawer (`DrawerWorkspaceHeader`), one scrubbable sends, opens and replies chart (`TrendChart`, with `CountUpText` and the staggered `reveal` entrance), sky kept for data and live state, status tones matching the web (emerald running, amber paused, rose issues), and the site's photo frames (`PhotoFrame`). Sign-in and onboarding sit on the brand backdrop (`SkyBackdrop`): the site's sheer sky photo, with a night version of the same photo in dark mode (the `SheerSky` asset's dark appearance), and `WTheme.onSky` for what is drawn on it. The launch screen and splash follow the theme too. Every color is a light/dark pair in `WTheme`.
- `Warmbly/Features/Workspace/` contains the tool directory, lists, editors, relation pickers and file controls shared across features. `WorkspaceQuery` reads a resource or a search page. `WorkspaceAction` handles pending actions and recent sign-in prompts.
- `Warmbly/Core/Models/WorkspaceDocument.swift` preserves JSON types for nested editor values such as automation node settings, conditions and form designs. Use each endpoint's wire keys when constructing an update.

The Xcode project uses `PBXFileSystemSynchronizedRootGroup`, so new Swift files under `Warmbly/` are picked up automatically; the pbxproj never needs editing for added files.

## Known limits

- Billing is read-only. Plan, payment, seat and balance changes stay outside the app. Sending, lead searches, placement tests and AI requests can consume an existing allowance.
- Availability of sign-in providers, mailbox sources and integrations depends on the selected server. Some providers require an administrator to approve access or update a setting in their own console.
- Links open in the app from `app.warmbly.com` only. A self-hosted dashboard link opens in the browser, though the app opens it from the notifications list or when pasted into the matching screen. Mailbox reauthorization, administrator grants, integration sign-in and the Slack account check need a server that reports `native_oauth_return`. See [Links, provider returns and notifications](DEVELOPMENT.md#links-provider-returns-and-notifications).
- The app starts in light mode. Settings > Appearance, and the gear on the sign-in screen (before anyone signs in), switch it to dark or to follow the system; the choice is stored on the device (`AppearancePreference`). Dark mode uses zinc neutrals on charcoal.
