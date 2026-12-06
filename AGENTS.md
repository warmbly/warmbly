# Warmbly Agent Notes

Warmbly sends and syncs campaign and warmup mail through distributed workers. The backend and consumer own relational state and business workflows. Workers execute sends, syncs, validation and heartbeats. Hosted and self-hosted use the same code and release images.

## Read before editing

Open the relevant sections for the task. These maintainer docs apply even when working from the repository root.

| Working on | Read first |
| --- | --- |
| Releases, migrations, workspace export, installers, local dev, CI or blog covers | [Development and release workflow](docs/maintainers/development.md). For commands and service URLs, see [local development](docs/content/docs/development/local-development.mdx). |
| Authentication, permissions, session tokens, tenant data, public inputs, logging, credentials or encryption | [Security and compliance](docs/maintainers/security.md). |
| Dashboard UI, shared controls, sockets, presence, audit or realtime features | [Dashboard and realtime](docs/maintainers/dashboard.md). For dashboard/API changes, also read the public API rules below. |
| Worker placement, fleet join/update, IMAP/SMTP or worker networking | [Worker and fleet architecture](docs/maintainers/workers.md) and [system architecture](docs/content/docs/development/architecture.mdx). |
| Campaign dispatch, scheduling, warmup content and pools, suppression, tracking or abuse detection | [Mail delivery and abuse controls](docs/maintainers/mail-delivery.md), [warmup content rules](docs/maintainers/development.md#warmup-content-and-deliverability) and [send safety](docs/content/docs/development/send-safety.mdx). |

## Scope and verification

- Keep module boundaries and choose the smallest complete change. Show real failures and preserve validation, recovery and existing behavior. Prefer typed columns/enums for fixed, queried or constrained data. Use validated `jsonb` for evolving read-then-execute payloads, with a typed Go boundary and a DB `CHECK` for discriminators.
- Go: format touched files with `gofmt -w` (or `make fmt`), check that `gofmt -l cmd internal` reports no files and run `make lint`. Formatting and lint are required gates. `go build ./...` is not a substitute.
- Frontend: run `pnpm typecheck` and `pnpm lint` in each touched frontend tree. For documentation site changes, run `pnpm types:check` and `pnpm lint` in `docs/`. Re-run the affected checks before pushing. Skip local product and Docker builds as general verification.
- Keep CI minimal. Touch `.github/` only to fix CI. Add tests only when requested. Preserve or fix affected tests and keep CI tests independent of Postgres, Redis and other running services. Skip the full Go test suite unless work specifically calls for it.
- Record UI proof for substantial visible changes via [the QA harness](qa/README.md). Use a scripted `qa/flows/` flow against this worktree's localhost stack, record from the main agent, and use the harness for publication and teardown. Skip proof for docs, backend-only and small visual tweaks. Read the QA playbook before recording.
- When committing, use one specific `feat: <explanation>` subject with no body or attribution footer. Keep code comments to one line explaining the non-obvious constraint. Use sentence case and avoid em dashes in user-facing content.

## Public API and docs

- Prefer additive API changes within a version and a new version for incompatible published behavior. Ask the user before changing dashboard API shape. Require an explicit API permission for API-key-capable routes and the matching organization permission for JWT callers.
- Side-effectful writes support `Idempotency-Key` or document why retries are safe. Error responses include stable `code` and `request_id`. List responses use `data` and `pagination` with opaque cursors and return `400` for invalid cursors or limits.
- Update matching customer docs in the same change. In `docs/content/docs/api/`, update `endpoints.mdx` for routes, `authentication.mdx` for auth as applicable, `permissions.mdx` for permission changes (table, presets, all three language tabs) and `error-codes.mdx` for errors. Update the relevant `guides/` page and register new pages in `guides/meta.json`.
- For self-host changes, update the corresponding `development/` page. Installer questions go in `install.mdx`, storage/retention/backup in `data-control.mdx`, and new env vars or database settings in `configuration.mdx`. Expose database-backed settings in admin too.
- Published docs use frontmatter `title` as the H1, omit sidebar icons and use trailing slashes on internal URLs. The engineering notes under `docs/maintainers/` sit outside the published MDX tree.

## Security and tenant boundaries

- Scope permission gates and data access to the same organization. Resolve `middleware.GetOrganizationID(c)`, require `organization_id` on org-owned reads and writes, and check referenced entities belong to the same org before any side effect. `user_id` is attribution. Apply the tenant check to every request-body ID that selects an organization asset.
- Preserve Argon2id and run `crypt.CheckPassword` on every new or changed password. Auth-sensitive flows use `verifyHuman` for browser CAPTCHA or native App Attest. Preserve single-use challenges and TOTP replay protection. Admin routes require both MFA and admin permission. Access, billing and ownership changes require fresh auth as defined by `RequireFreshAuth`.
- Bind federated identities by `(issuer, subject)` and require the account password before linking an existing password account by email. Verify every token against its specific purpose via `VerifyToken` (HS256, expiry required). Keep agency portal purposes isolated, preserve the 32-byte `AUTH_SECRET`/`JWT_SECRET` floor, and revoke invalidated sessions and realtime sockets.
- Preserve security headers, browser WebSocket origin checks and HTTPS/HMAC/SSRF protection for webhooks by default. Keep node and edge tokens scoped to their respective internal route groups. Workers use internal APIs for relational data. Fleet nodes get brokered access to privileged operations and carry no cloud credentials.
- Validate user-chosen public names through `internal/pkg/displayname` at every write and sanitize stored values at render time. Keep internal failures private behind a request ID. Keep secrets, credentials and sensitive payloads out of logs, errors and analytics. Use the correct ciphertext key domain and `mailcred.Sealer` for mailboxes.
- In this public repository, describe security invariants and keep vulnerability details and CASA evidence outside the tree. Update the private evidence pack when changing a control. Never commit credentials or scanner output.

## Migration, rollback and self-hosting

- Number migrations against current `main`. Use the next six-digit version with matching `.up.sql` and `.down.sql`. Run `make check-migrations` before pushing. If versions collide, renumber only the unreleased migration.
- Keep the previous release compatible with the new schema, and accept old data and queued messages in the new release. Preserve writes through rollback. Use expand-and-contract, tolerant readers before new producers, compatible defaults and resumable backfills outside the deploy transaction. Keep credentials and key versions overlapping. State the supported version window when it changes.
- Hosted uses one migration job with a direct DB connection before services roll. Migration failure blocks deploy. Never auto-force a version, clear a dirty flag or run a down migration. Keep direct `PRIMARY_DB` and startup migrations as self-host defaults. Cloud dependencies stay opt-in. Preserve existing config, keys, data, unattended install and backup/restore. Verify self-host behavior as well as affected hosted paths.
- Register each new org-owned table in `internal/app/orgtransfer/spec.go` under `Tables` or `ExcludedTables` with a reason. Check tenant scope, FK import order, group dependencies, ciphertext key domains, instance-local resets and blob portability. Update the feature guide and `guides/workspace-export-import.mdx` for portability changes.
- Published shell installers remain POSIX, idempotent and safe on truncated downloads. Keep `main "$@"` last, honor unattended flags and preserve existing config and keys. Run `make installer-sha` then `make installer-check` for `site/public/install.sh`, and `make cli-sha` then `make cli-check` for CLI installers. Fleet `/join.sh` is served from one embedded source and verified with `make join-check`. Keep fleet updates pull-based.

## Product invariants

- Dashboard changes use shared themed primitives and preserve touch and keyboard access. Open the dashboard reference for pickers, drawers, selection, confirmations and routes back. Prefer socket invalidation over polling where an event exists. Keep presence ephemeral and organization-scoped event delivery permission-aware.
- Preserve the control-plane and worker split, per-worker routing, pull-based lifecycle, brokered secrets and placement over live state. Preserve provider-specific mail behavior and recover from unsupported optional IMAP dialects without reclassifying network failures.
- Enforce consent, authentication, provider limits, suppression and per-mailbox pacing. Preserve warmup pool eligibility and intentional tier crossings, per-mailbox budgets, shared send-time admission and outcome handling. Every campaign send requires a reservation resolved exactly once. Preserve ambiguous dispatches for reconciliation. Every acknowledged worker send emits a per-task result.
- Keep warmup wording validation, the opt-in mailbox filter tag and the content library/repeat window contract. Keep existing abuse guards and appeal/re-entry behavior. Preserve evidence-based holds and the distinction between spam placement throttling and misconduct. Avoid claims that wording or local checks guarantee inbox placement or improve reputation.
