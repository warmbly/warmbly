# Development and release workflow

## Purpose

Warmbly is an email warmup and cold outreach platform.

At a product level, the app does four main things:

- manages sender accounts and their assignment to workers
- sends campaign and warmup mail through distributed workers
- syncs mailbox state back into the platform
- tracks opens, clicks, replies, suppression, and deliverability signals

The backend API is the control plane. Workers are the execution plane.

It ships as a hosted service and as a self-host, and the two are the same code.
The front door for the self-host is one command,
`curl -fsSL https://warmbly.com/install.sh | sh`, which pulls the published
release images and needs no clone and no compiler. `--wizard` turns it into an
interactive install that asks the data-control questions up front: where each
store lives, what is kept and for how long, how it is backed up. The script is
`site/public/install.sh` and it has its own rules below; the docs are
`docs/content/docs/development/install.mdx` and `data-control.mdx`.

## Working In This Repo

### Warmup content and deliverability

- Warmup mail reads as ordinary correspondence and never describes itself. The one exception is the opt-in per-mailbox filter tag (`email_accounts.warmup_filter_tag`, off by default), appended after linting to warmup a mailbox receives so its owner can filter it elsewhere; never turn it on by default or extend it to other mail. `generation.ValidateWarmupWording` refuses any outgoing turn that calls itself simulated, diagnostic, hypothetical, fictional, automated, generated, a test message or a warmup; generation, review and the hand-written library all have to pass it. No fixed phrases, shared subject prefixes or repeated footers.
- Content never runs out. New threads draw from the hand-written library (`internal/tasks/warmup_library_*.go`) and the AI bank together, preferring what neither mailbox saw in `repository.WarmupContentRepeatWindow`, then the least recently seen. Do not add a path that defers sending for lack of fresh content, and do not reintroduce a lifetime per-mailbox exclusion.
- A library thread's ID is derived from its theme and opening, so editing one retires it and threads in flight on it close. Keep the library above the floor `TestStaticLibraryReadsAsOrdinaryMail` enforces.
- Do not add random strings, fabricated reply prefixes, invented relationships or other cosmetic variation to disguise repetition. Content variation never bypasses mailbox consent, authentication checks, provider limits, suppression or pacing.
- Do not claim that wording or local checks guarantee inbox placement, improve reputation or prevent provider suspensions.

CI is strict. `go build ./...` succeeding is not enough - `golangci-lint` runs `gofmt` as part of its checks, and a single unformatted import block or mis-indented doc comment will fail the PR even when the code compiles cleanly. Before declaring any Go change done:

- run `gofmt -w` on every Go file you touched (or `gofmt -w internal/ cmd/` to be safe)
- run `make lint` locally when the toolchain is installed, or at minimum `gofmt -l ./...` should print nothing
- do not rely on `go build` as the "ship signal" - it ignores formatting and stylistic lint rules that CI enforces

Other CI-touching rules:

- the frontend trees (`admin/`, `web/`, `site/`, `qa/`) each have their own CI jobs; run `pnpm typecheck` in any tree you touched and `pnpm lint` when the rules are non-trivial
- never push without first re-running the relevant `*build*` / `*typecheck*` / `*lint*` step on the affected tree
- a `make lint` (or `gofmt -l`) failure is always a real CI failure; do not push hoping it will pass
- keep CI fast and minimal. Do not add a job, a matrix entry or a step for a feature. Touch `.github/` only to fix CI itself
- CI has no database. The only Postgres in it is the Migrations job, which applies every migration to an empty database

Migrations are numbered against `main`, not against your branch:

- a new migration takes the next six-digit version after the highest one on `main`, with a matching `.up.sql` and `.down.sql`
- two branches that each pick "the next number" independently are both green alone and collide once both merge; golang-migrate then refuses to build its source driver and the backend restart-loops at boot, so nothing deploys
- run `make check-migrations` (also a prerequisite of `make lint`, and its own CI job) before pushing anything that adds a migration
- if a duplicate does reach `main`, renumber the migration that has NOT been released yet. The other one is already recorded in deployments' `schema_migrations`, and renumbering it makes them re-apply it

### Tests are opt-in

Do not write tests by default. A change is done when it is formatted, lints and typechecks, not when it has a test.

- add a test only when the user asks for one
- never add a test that needs Postgres, Redis or any other running service (no `WARMBLY_TEST_DB`-style env-gated tests, no `TestLive*`); CI cannot run them
- when a change breaks an existing test, fix or delete that test; do not add new ones around it
- do not add test fixtures, golden files, mutation checks or "regression" cases to a fix that was not asked for them

### Deployment and rollback compatibility is required

Every change must support the mixed versions present during a rolling deployment
and the supported rollback window. This includes database schemas and stored
data, public and internal APIs, worker protocols, queued events, cache formats
and credentials. State the supported version window when it changes.

- The previous application release must keep working after the new migration.
  The new release must accept data and queued messages written by that previous
  release. A rollback must preserve writes accepted by the new release.
- Use expand-and-contract changes: add compatible fields or tables first, deploy
  tolerant readers and any coordinated dual writes, backfill with a resumable
  job, then switch callers. Remove or rename old representations only in a later
  release, after every old service and worker has drained and the rollback
  window has closed. Never combine the expansion and removal in one deployment.
- A new required field needs a compatible default or a staged nullable period.
  New event variants and enum values need readers that can handle them before
  producers emit them. Retained Kafka messages, retries and delayed jobs count
  as old producers too; preserve codec and schema compatibility.
- Keep credential and encryption-key overlap until all readers and writers use
  replacements. Rollback instances must use credentials and keys compatible with
  the current data. Reverting configuration is not a data migration.
- Hosted deployments run one migration job before rolling application services,
  using the release's backend image and a direct database connection. Services
  verify schema readiness. Migration failure blocks deployment; never force a
  migration version, clear a dirty flag or run a down migration automatically.
  Self-host startup migrations remain supported by default.
- Review schema-lock duration and backfill cost. Keep large backfills out of the
  deployment transaction. Think through old-code/new-schema behavior,
  new-code/old-data behavior and rollback when a change touches a shared
  contract. Document any intentional breaking change and its transition plan
  before deploying it.

### Self-hosting remains a first-class deployment

Hosted infrastructure changes must be opt-in and preserve existing self-hosts.
The hosted service and self-hosts use the same application code and release images.

- An existing self-host's configuration must keep working after an upgrade.
  New cloud, pooler and CI settings are optional and default to the existing
  behavior. In particular, direct `PRIMARY_DB` connections and backend startup
  migrations remain the self-host defaults.
- A self-host requires no AWS account, hosted control plane, PlanetScale,
  Confluent, GitHub Actions, paid license or cloud credential. Preserve the
  supported local database, cache, event bus, blob storage and key providers.
- Keep the one-command installer, interactive wizard, unattended flags,
  documented Compose deployments, backup/restore and workspace portability
  functional. An upgrade must preserve configuration, encryption keys and data.
- Configure hosted-only deployment policies in infrastructure or explicit
  settings. Do not infer a cloud dependency from production mode, and do not
  require a hosted service to install, start, upgrade or recover a self-host.
- Verify the default self-host path as well as any new hosted path. Update the
  self-host configuration and upgrade docs when adding an optional setting.

Docs stay in sync:

- the customer docs site lives in `docs/` (Fumadocs, served at docs.warmbly.com); content is MDX under `docs/content/docs/` in three sections: `guides/` (product behavior), `learn/` (fundamentals), `api/` (API reference)
- any change that alters user-visible behavior must update the matching docs page in the same change: a new or changed endpoint updates `api/endpoints.mdx` (scope map) and, where relevant, `api/authentication.mdx`; a new or changed API permission updates `api/permissions.mdx` including the permission table, presets, and all three language tabs in the constants section; a new or changed error code updates `api/error-codes.mdx`; a new or changed product feature, default, limit, or setting updates the relevant `guides/` page (or adds one, registered in `guides/meta.json` under the right section group)
- removing or renaming a feature, endpoint, or permission means removing or updating its docs too; do not leave stale docs behind
- self-hosting behavior has its own pages under `docs/content/docs/development/`: a change to the installer or to what it asks updates `install.mdx`; a change to where a store lives, how long something is kept, or how an instance is backed up or moved updates `data-control.mdx`; a new environment variable updates `configuration.mdx`, and a new database-backed setting updates its table there as well as the admin panel
- follow the docs conventions: frontmatter `title` is the H1 (no `#` heading in the body), no decorative sidebar icons (pages and `meta.json` sections carry no `icon`; the source loader has the lucide icon plugin disabled, and code-sample tabs use the real language logo instead), sentence-case headings, no em dashes in prose, internal links use trailing slashes (`/guides/mailboxes/`)
- verify with `pnpm types:check` and `pnpm lint` in `docs/` (the site is a fully static export; `pnpm build` writes `out/`)

Commit hygiene:

- when instructed to make a commit, use the subject format `feat: <explanation>`
- one line, no body. Make the line long and specific (what changed and where), not a stub like `feat: fix docs`
- no `Co-Authored-By:` or other AI/agent attribution footers; rewrite any commit that has one before opening or updating a PR

Copy / writing style:

- do not lean on em dashes. Use them sparingly, only when one is genuinely the clearest option; prefer a period, comma, colon, or parentheses instead. This applies to user-facing copy and microcopy in `site/` and `web/`, and to docs. Overusing em dashes reads as machine-written.

Code comments:

- keep them short: one line stating the non-obvious constraint or intent. No multi-line essays; if a comment needs a paragraph, the explanation belongs in docs or the PR description

Data modeling / representation:

- we are happiest with the most **type-safe** option, but the rule is: pick the **most effective option for the actual use case**, not type-safety for its own sake.
- prefer real typed columns / enums when the data is fixed-shape, queried or filtered in SQL, or benefits from FK integrity.
- a `jsonb` column is the right call when the data is a free-form, evolving, read-then-execute blob that isn't filtered in SQL (e.g. the `sequences.conditions` branching tree and `sequences.action` node config) - keep it type-safe at the app boundary with a Go struct + validation on write, and a DB `CHECK` on any discriminator column.

### Workspace data stays portable

A customer can export their whole organization to an archive and import it on another instance (`internal/app/orgtransfer`, Settings > Data, `warmblyctl org export|import`). That only keeps working if every new piece of org-owned data is added to it deliberately. Data that isn't in the registry is silently absent from every archive, and nobody finds out until a migration lands on the other side missing a feature's data.

So: **a migration that adds an organization-scoped table is not done until that table is in `internal/app/orgtransfer/spec.go`.** Add it to `Tables` with its data group and scope, or to `ExcludedTables` with the reason it must not travel. There is no third option; leaving it out is the bug.

When you add one, work through:

- **Scope.** The `WHERE` fragment selecting that table's rows for one organization, with `$1` as the org id. Use a subquery against a parent when the table has no `organization_id` of its own.
- **Order.** `Tables` is applied top to bottom on import, so a table must sit below everything it references.
- **Group.** Which `models.OrgDataGroup` it belongs to. If a NOT NULL foreign key crosses a group boundary, add the dependency to `Requires` in `models.OrgDataGroupCatalog` - otherwise a user who deselects the target group gets an import that aborts on a constraint. Nullable crossings need nothing; the importer blanks them.
- **Secrets.** Any column holding ciphertext needs a `SecretColumn` with the right `KeyDomain`. Warmbly has three and they are not interchangeable: `KeyDomainInstance` is `CREDENTIALS_ENCRYPTION_KEY`, `KeyDomainOrgDEK` is the per-organization DEK, and `KeyDomainMailbox` is mailbox credentials, which hold either (a `dek1:` prefix marks the org DEK, chosen by `MAILBOX_CREDENTIALS_SEALING`; see `internal/app/mailcred`). Getting this wrong produces mailboxes that authenticate against nothing.
- **Instance-local columns.** Anything naming a worker, a queue handle, a Stripe object, or a sync checkpoint belongs in `ResetOnImport`, or the whole table in `ImportSkip` when it only means something on the instance that wrote it.
- **Blobs.** A column holding an object-storage key needs a `BlobColumn` so the bytes travel with the rows.

Rows move as `jsonb` in both directions, so adding a *column* to an existing table needs no code change: the exporter emits it and the importer intersects against the destination catalog. Only new tables need registering.

The same applies to the customer-facing side of a feature: if it stores org data, its docs page and `docs/content/docs/guides/workspace-export-import.mdx` should agree about whether that data moves.

### The installer is a published artifact

`site/public/install.sh` is the one-command self-host installer, served
verbatim from the static site at `https://warmbly.com/install.sh`. What is in
the repo is byte for byte what a stranger pipes into their shell, which makes
it the highest-consequence file here that is not Go.

It is a wizard: an animated stepper, arrow-key and vim menus, live pull and
health screens, a review pass, and a `--demo` mode that plays the whole thing
while installing nothing. `docs/content/docs/development/install.mdx` documents
it and `data-control.mdx` documents what its questions decide; the
`warmbly-install` skill is the agent-facing version.

Rules, all of them learned from breaking them:

- **POSIX sh, not bash.** It runs under whatever `/bin/sh` the host has, which
  on Debian and Ubuntu is dash. A `sh -n` that passes under your own shell
  proves nothing about that; `make installer-check` runs `dash -n` and
  `shellcheck -s sh`
- **`set -eu`, everything in a function, `main "$@"` on the last line**, so a
  truncated download executes nothing. Watch for `[ x ] && y` as a function's
  LAST command: it returns non-zero when the test fails, and under `set -e`
  that ends the run. Use an `if`, or end with `return 0`
- **Nothing drawn inside a redraw loop may be wider than the terminal.** A
  wrapped line is two physical rows while every `ESC[nA` counts logical ones,
  so one long option hint makes the menu draw over itself and over whatever was
  on screen before it. Everything in a loop goes through `fit`
- **The screen is not ours.** It appends by default, `--clear` is opt-in, and
  `ESC[3J` (erase scrollback) is never sent
- **Regenerate the checksum.** `site/public/install.sh.sha256` is what makes
  "download, verify, read, run" a real alternative to piping into a shell.
  `make installer-sha`, and CI fails when the two disagree
- **Every answer is a flag and a `WARMBLY_*` variable.** An install that can
  only be driven by keyboard cannot be driven by Ansible, cloud-init or an
  agent, and the wizard exists to be optional
- **Idempotent.** A second run adopts the existing `.env`, never regenerates a
  secret (a new `CREDENTIALS_ENCRYPTION_KEY` is permanent data loss) and never
  moves an existing data root

Run `make installer-check` before pushing a change to it (POSIX parse,
shellcheck, `--help`, `--demo`, `--print-env`, a compose file per answer shape,
a pty width regression test, and the checksum). `make installer-demo` is how
you see a UI change without installing anything.

`site/public/cli.sh` is the second published script, served at
`https://warmbly.com/cli.sh`, and it installs the `warmbly` CLI rather than an
instance. Every rule above applies to it, plus two of its own:

- **It verifies what it downloads.** The release publishes `checksums.txt`
  next to the archives, and a mismatch installs nothing rather than warning.
  Never weaken that to a warning
- **Release assets are named without the version**, so
  `releases/latest/download/warmbly_<os>_<arch>.tar.gz` resolves with no
  GitHub API call. The unauthenticated API is rate limited per IP, which is
  what breaks a curl installer on a shared runner. `scripts/build-cli.sh` and
  the platform list in `cli.sh` have to agree; `make cli-check` fails when they
  do not

`make cli-check` runs the whole thing (POSIX parse, shellcheck, `--help`,
`--dry-run`, a real install from a local mirror, checksum tampering, uninstall,
the PowerShell parse and the checksum), and `make cli-sha` regenerates the
checksum after any edit. `site/public/cli.ps1` is the Windows half.

### Verification: what to run, what to skip

Keep the loop fast. The signals that matter are formatting, lint, and typecheck - not local builds or browser automation.

Always, before calling a Go change done:

- run `make fmt` (or `gofmt -w cmd internal`); `gofmt -l ./...` must print nothing
- run `make lint` (golangci-lint, which first runs `make check-migrations`)

For frontend changes, run `pnpm typecheck` and `pnpm lint` in any tree you touched.

For a change to `site/public/install.sh`, run `make installer-check`; it is the
same script CI runs and it regenerates nothing, so a stale checksum fails there
exactly as it will in CI. For `site/public/cli.sh` or `cli.ps1`, the equivalent
is `make cli-check` (and `make cli-sha` after any edit).

Do not:

- do not run `go build ./...`, `pnpm build`, or docker image builds as a "did it work" check. They are slow and are not what CI gates on. `go run` (via the make dev targets) already compiles; `make fmt` + `make lint` + `pnpm typecheck` are the real signals.
- do not write Python or ad-hoc browser scripts, and do not drive the app step by step from screenshots or accessibility snapshots. Browser automation lives in `qa/` and only records proof for a PR (below); it is not a test gate, and manual verification against the native dev stack stays the user's job.
- do not run the Go test suite as a default gate unless the task is specifically about those tests.
- do not write new tests unless the user asks (see "Tests are opt-in").
- do not push hoping CI passes; a `gofmt -l` / `make lint` / `pnpm typecheck` failure is always a real CI failure.

### Visual proof on pull requests

Record proof only for a UI change a reviewer should actually see; most changes need none. `qa/` is the harness and `qa/README.md` is its playbook; read it before the first recording.

- record for: a new page, dialog, drawer or multi-step flow; a redesigned or re-laid-out screen; a changed interaction (new controls, new states, a different path through a task); a visible bug fix where the before was visibly broken; or when the user asks for it
- skip for: anything without a visible change (backend, API, migrations, workers, tests, CI, docs, refactors, dependency bumps) and small visual tweaks (copy, a label, an icon, spacing or colour nudges), which the PR text describes instead. When unsure, skip
- a follow-up commit is re-recorded only when it changes what the proof shows

- write a scripted flow in `qa/flows/` from the code you changed, run `pnpm proof <filter>` in `qa/`, and read only pass or the failing step. Never screenshot your way around the page; `pnpm aria <path>` prints the accessibility tree when you need a selector
- record against this worktree's own stack (`pnpm stack up`, in the smallest of `lite`, `full`, `sandbox` the flow needs), never another session's and never anything but localhost: the repository is public and so is everything attached to its PRs
- publish with `pnpm share` once the PR exists. The first publish goes into the PR description; every later one is a comment showing before/after of only the stills that changed. Record follow-ups with `pnpm proof:fresh` so the comparison starts from fresh seed data. Media reaches GitHub only through `gh --attach`, never an image host, a commit or another repository
- keep shot names stable across commits, because follow-up comments diff stills by name
- the machine is shared: record from the main agent, never from fanned-out subagents (a machine-wide lock runs one recording at a time, so they would only queue while each holds a context), and `pnpm stack down` once the proof is published

### Blog covers share one format

Every post under `site/src/content/blog/` sets `cover: '/blog/<slug>.webp'`, and every cover follows the same recipe so the blog reads as one series. The masters live in the Branding Figma file, section "Blog covers · v3 glass graphics (1600 × 1000)"; start a new cover by duplicating one of those frames, not from scratch.

- **Size.** 1600 × 1000 (16:10, the blog grid's aspect), exported as WebP to `site/public/blog/<slug>.webp`. Keep labels inside the central 2:1 band so the social crop does not cut them
- **Background.** A soft generated photograph, new for each post: sheer fabric, frosted or fluted glass, mist, long-exposure water, in pale blue, lavender, aqua or peach, with no objects, people, text or logos. Never reuse `src/assets/textures/` (those belong to the landing page) or another post's background
- **One graphic.** A single large shape that states the post's idea (a ramp of bars, a pool with one member pulled out, two domains that never overlap, rows of evenly spaced sends), drawn directly on the photo in frosted glass: white fill at roughly 35 to 80% opacity, a 2px white outline, background blur and a soft shadow. At most one accent colour, on the focal element. The photo must stay visible around and through it; fade it out at the edges rather than filling the frame
- **Labels.** Two to four glass pill chips (white at about 78%, Inter Semi Bold 24 in slate-900, an optional Regular part in slate-600, an optional status dot) carrying the post's real numbers. Those numbers must agree with the post and with the [mail delivery policy](mail-delivery.md#sending-safety-policy)
- **Never.** No app windows or dashboard screenshots, no opaque white cards, no 3D icons, envelopes, shields or stock clouds, no post title on the cover (the page already shows it)
- **The fallback is not a cover.** `BlogCover.astro` falls back to a landing-page texture when `cover` is missing; a published post does not rely on it

## Local Development

Event codec: `json` is the default the Makefile and docker-compose set, because it needs nothing. `avro` works too: the worker command and result envelopes carry an `any` body, and a schema is derived for each from the declared registry in `internal/models/event_variants.go` (see `event_schema.go`), so a new event type is not carried until it is added there. It is only compiled into the `-kafka` images and resolves every event against `SCHEMA_REGISTRY_URL`. `tracking-events` reads the same setting: the consumer decodes both of its topics with one codec, so the Rust publisher honours `CODEC_PROVIDER` on Kafka as well as on NATS. Avro there needs a Schema Registry and is refused at boot without one; JSON needs nothing.

Infra runs in docker; the Go services and frontends run natively on the host for fast iteration - no docker image rebuilds when you change app code. Targets live in the `Makefile`.

- `make dev` - the one-command stack: brings up the docker infra and waits for postgres, applies migrations, loads seed fixtures (skip with `SEED=false`), installs web + admin deps on first run, starts realtime and tracking as containers, then runs backend + forms + consumer + worker + dashboard + admin in one terminal. Login: dev@warmbly.com / password123, with the emailed login code in Mailpit at http://localhost:18025. Ctrl-C stops the app; infra stays up.
- `make infra` - start the backing services in docker (postgres, redis, nats, mailpit). Run once; leave running. Kafka, Schema Registry, localstack, cloud-tasks, and stripe-mock are gone; the stack is no-cloud by default (NATS, local KMS, filesystem blobs, in-process tasks).
- `make backend` - run the API natively on `:8080` (applies the embedded migrations on boot against the docker postgres).
- `make consumer` / `make worker` - run those Go services natively, each in its own terminal. Both register themselves as fleet nodes on their first heartbeat, so they show up in `warmblyctl fleet list` without any enrolment step in dev. Workers are interchangeable, so one is enough; run a second `make worker WORKER_ID=<uuid>` in another terminal when you want to watch placement spread mailboxes across a fleet. The workers read encrypted DEKs through the backend's `/internal/dek` endpoint (the prod `http` provider, no worker DB), so `make backend` must be running and their `INTERNAL_API_TOKEN` must match (the targets are pre-wired to match).
- `make run` - backend + forms + consumer + worker together in one terminal (Ctrl-C stops all).
- `make forms` - the public forms service natively on `:8090` (`cmd/forms`): builds the `forms/` TanStack app, then serves it plus the embed loader and public submissions. No database; it resolves forms and forwards submissions through the backend's internal API, so `make backend` must be running and `INTERNAL_API_TOKEN` must match (pre-wired). The backend's `FORMS_DOMAIN=localhost:8090` makes dashboard share links point at it; `make forms FORMS_PORT=8091` (matched on `make backend`) moves it when worktrees share the machine. `make forms-web` runs the Vite dev server (:5175) for iterating on the app itself.
- `make portal` - the portal service on `:8095` under wrangler's local workerd, from the Cloudflare config: builds `portal/`, then serves connect links, reports and `/embed.js` with `localhost:8095` as its shared address. The backend's `PORTAL_DOMAIN` and `PORTAL_EDGE_TOKEN` are pre-wired to match; without it running, dashboard connect and report links point at nothing. `make portal-web` runs the Vite dev server (:5176).
- `make sandbox` - fully working demo environment: seeds the "Sunrise Labs" showcase org (live mailboxes: SMTP -> mailpit, IMAP -> dovecot, credentials sealed with `CREDENTIALS_ENCRYPTION_KEY`) and runs the simulator that plays the internet (delivers mail into dovecot inboxes, opens pixels, clicks tracked links, replies as contacts). Needs `make run` + `make tracking` alongside. Docs: `docs/content/docs/development/sandbox.mdx`.
- `make tracking` / `make realtime` - the Rust tracking pixel service (:3000) and Elixir/Phoenix websocket fanout (:4000). Deliberately kept out of `make run`; start them only when needed, and only if you have the cargo / elixir toolchains on the host.
- `make web` / `make admin` / `make site` - frontend dev servers (5173 / 5174 / 4321), pointed at the native backend.
- `make seed` - load fixtures (after the backend has applied migrations).
- `make fmt` / `make lint` - format and lint Go.
- `make installer-demo` - walk the self-host installer's wizard with nothing installed: the real questions and review, a played pull and start. No Docker, no network, no file written. `WARMBLY_DEMO_FAST=1` collapses the animations while iterating on them.
- `make installer-check` / `make installer-sha` - everything CI runs against `site/public/install.sh`, and the checksum regeneration that has to follow any edit to it.

Prefer native `make backend` over rebuilding the docker backend image: docker rebuilds are slow because the image bakes in the migrations and the compiled binary, so a one-line change means a full image build + container recreate. The native targets skip all of that. The dockerized hot-reload flow (`make app`) and prod-image smoke test (`make up`) remain available when you specifically need containers.

Dashboard realtime:

- dashboard experiences should be realtime by default. When emails arrive, contacts are added, records change, or any dashboard-visible feature updates, the dashboard should reflect it live without requiring a manual refresh
- aim for a responsive, Discord-like product feel: presence, counts, lists, detail panes, notifications, and workflow state should stay current across every dashboard feature where live updates are meaningful
- when changing dashboard behavior, it is acceptable to safely change the API structure if a better solution exists. Before making an API shape change, ask the user how they want to handle it, especially when the current API may already be published or backwards compatibility might require a new API version

Public API quality bar:

- treat customer-facing API changes as contract changes. Prefer additive changes inside a version, and use a new API version for incompatible behavior once an endpoint is published
- every API-key-capable route must have an explicit API permission gate and, for JWT callers, the matching organization permission gate
- side-effectful POST/PATCH/PUT/DELETE endpoints should support `Idempotency-Key` or have a documented reason why retries are naturally safe
- error responses should include stable machine-readable `code` and `request_id` fields in addition to human-readable text
- list endpoints should use consistent `data` plus `pagination` shapes with opaque cursors; invalid cursors or limits should return `400` instead of being ignored
- webhook endpoints must stay HMAC-signed, HTTPS by default, and protected against obvious SSRF targets. Only development/self-hosted environments should opt into unsafe webhook URLs

## System Shape

- `cmd/backend`: API and business orchestration
- `cmd/consumer`: consumes Kafka events and updates platform state
- `cmd/worker`: execution worker for send/sync operations
- `cmd/cli`: the `warmbly` CLI, the customer-facing one. A signed-in, multi-host client of the public REST API (`internal/cli/*` holds its config, HTTP client and renderers). It never serves HTTP and never touches Postgres; `cmd/warmblyctl` is the operator's CLI and keeps the database half. The directory is `cli` and the binary is `warmbly`, so every build target names its output explicitly (`-o warmbly`), and `go install` needs the rename documented in `docs/content/docs/api/cli.mdx`
- `cmd/forms`: the public face of hosted lead-capture forms (`internal/formserver`): serves the built `forms/` app, per-form page shells (with the per-form embed CSP), the embed loader and public submissions on their own origin (`FORMS_DOMAIN`). No database; the backend's internal API is its only dependency, like the tracking service
- `forms/`: the public form page app (React + TanStack Router/Query/Form, Vite CSR build). Renders a published form from the same-origin `/api/forms/:publicID`, submits to `/api/forms/:publicID/submit`; the Go forms service hosts the build
- `portal/worker`: the portal service, client connect pages, shared reports and `/embed.js` on the shared `PORTAL_DOMAIN` and every verified agency portal domain, plus the dashboard (`DASHBOARD_ORIGIN`) on the latter. No database; the backend's portal internal routes (`PORTAL_EDGE_TOKEN`) are its only dependency. One source for both deployments: a Cloudflare Worker on Warmbly Cloud (`deploy/cloudflare/portal/wrangler.jsonc` is the only Cloudflare-specific file) and workerd on a self-host, so every platform binding but `ASSETS` needs a fallback and the entry module exports nothing but its handler. Connect and report links are only ever built on it
- `portal/`: the client page app the portal service serves under `/_portal/` (React + TanStack Router/Query, Vite CSR build): `/connect/$token` and `/r/$token`, calling the same-origin `/api/connect/...` and `/api/reports/...`. `portal/public/embed.js` is the loader
- `tracking/`: open and click tracking service
- `realtime/`: websocket fanout service
- `web/`: in-product frontend (dashboard). Customer-facing only: it holds no platform-admin screens, and operator tooling must not be added back here
- `admin/`: platform admin panel (:5174), the single operator surface. Workers, users, orgs, warmup, campaigns, analytics, audit. Every route sits behind `RequireAdmin` and the backend's `RequireAdminPermission` gates
- `qa/`: the proof harness (scripted Playwright flows recording 1080p walkthroughs and stills for pull requests, published with `gh --attach`). Its own package; see `qa/README.md`
- `site/`: public marketing site (Astro 5 + Tailwind v4). `site/public/install.sh` is the self-host installer served at warmbly.com/install.sh and `site/public/cli.sh` is the CLI installer served at warmbly.com/cli.sh (with `cli.ps1` for Windows), each with its checksum next to it; see the rules above before touching either
- `deploy/`: production deploy manifests, infrastructure, and runtime config. `deploy/split-cloud/` is the three-provider shape (control plane on a container host, bus + cache + fleet on machines you own, database + root key + object store in a cloud region), documented at `docs/content/docs/development/split-deployment.mdx`
- `docs/`: documentation site (docs.warmbly.com); product guides, API reference, and self-hosting/engineering docs under `content/docs/development/`
- `scripts/`: one-off tooling (codegen, migrations, installer checks, local dev utilities)
- `skills/`: agent playbooks shipped with the repo (`warmbly-cli` for the `warmbly` CLI, `warmbly-api` for the same product surface through `warmblyctl`, `warmbly-ops` for instance administration, `warmbly-install` for standing an instance up and moving it). A command an operator can run is not usable by an agent until it is in one of these

## Source Anchors

These files are the fastest way to rebuild context:

- `README.md`
- `docs/content/docs/development/architecture.mdx`
- `docs/content/docs/development/install.mdx` and `data-control.mdx` (what a self-hoster is asked, and what each answer decides)
- `site/public/install.sh` (the installer itself)
- `cmd/worker/main.go`
- `internal/app/worker/assignment.go`
- `internal/tasks/email_task.go`
- `internal/repository/pg_worker.go`
- `internal/repository/pg_warmup.go`
