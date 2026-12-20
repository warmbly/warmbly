# Twenty CRM Integration — Reconciliation & Bug-Fix Blueprint

## 1. Rule Compliance & Pattern Alignment

This blueprint reconciles `internal/app/twenty/`, `internal/pkg/twentyrest/`, `internal/app/integration/`, `internal/app/crm/`, and `web/src/app/app/integrations/_crm/` against:
- **Repository architecture & conventions (`AGENTS.md`):**
  - Sibling CRM provider packages (`internal/app/hubspot/` and `internal/app/pipedrive/`) keep `Service` as the single receiver implementing both `crm.External` and `crmmode.Provider`, with file names `client.go`, `service.go`, `settings.go`, `contacts.go`, `push.go`, `pull.go`, `drain.go`, `activity.go`, `webhook.go`, `mapping.go`, `imports.go`.
  - **Code comments & error messages:** One-line comments stating non-obvious constraints; user-facing copy free of em dashes (`—`) and matching sibling provider phrasing.
  - **Security & tenant isolation:** Every repository read/write is scoped by `organization_id`, credentials are resolved via `Connections.ConnectionConfig` with key-domain isolation, and no secrets or provider payloads leak in `errx` responses.
  - **Deployment & rollback compatibility:** No destructive schema changes; all fixes operate within the existing `000465`–`000467` schema and `internal/app/orgtransfer/spec.go` contract.
  - **Frontend (`web/`):** Reuses shared CRM wizard/settings/editor components (`web/src/app/app/integrations/_crm/`) and follows Tailwind + TanStack Query + `crmProviders.tsx` conventions.
- **Formatting & lint gates:**
  - `gofmt -w internal/ cmd/` (must produce empty `gofmt -l ./...`)
  - `make lint` (`golangci-lint` + `make check-migrations`)
  - `pnpm typecheck` and `pnpm lint` in `web/`
  - `pnpm types:check` and `pnpm lint` in `docs/` (if any docs are adjusted)

---

## 2. Audit Findings: Structural Drifts, Naming/Pattern Mismatches & Bugs

### A. Structural & Naming Drift vs. `internal/app/hubspot/` and `internal/app/pipedrive/`

| ID | Area | Current State in `twenty` | Sibling Pattern (`hubspot` / `pipedrive`) | Impact / Drift Severity |
|---|---|---|---|---|
| **D1** | **Receiver split (`Service` vs. `CRMExternal` embedding)** | [`internal/app/twenty/push.go`](internal/app/twenty/push.go:22) defines a separate `CRMExternal` struct embedded in `Service` ([`internal/app/twenty/service.go:125`](internal/app/twenty/service.go:125)). `CRMExternal` has its own `repo`, `conns`, `cache`, `realtime` fields and **bypasses `Service`'s client cache** (`s.clients`) by calling `NewClientForWorkspace` on every `activeClient` call ([`internal/app/twenty/push.go:84`](internal/app/twenty/push.go:84)), and `CRMExternal.Active` duplicates `Service.Active` ([`internal/app/twenty/push.go:58`](internal/app/twenty/push.go:58)). | `hubspot` and `pipedrive` implement all `crm.External` methods directly on `*Service`, sharing `s.mustResolve` / `s.resolve` and `s.clients`. | **High:** Splits state, bypasses client cache + `Forget()`, forces `Drainer` to construct ad-hoc `d.external()` wrappers that ignore `d.ClientFactory`. |
| **D2** | **Duplicate `CRMRepository` / `CRMProviderRepository` calls in `Drainer` vs. `Service`** | [`internal/app/twenty/drain.go:38`](internal/app/twenty/drain.go:38) defines a standalone `Drainer` struct with duplicated dependency fields (`Repo`, `CRM`, `Contacts`, `Connections`, `Holds`, `Realtime`, `Cache`) and `d.external()` / `d.pusher()` helpers that lose `Service.client` caching and `Service.settingsRow`. | `hubspot/drain.go` and `pipedrive/drain.go` define `(s *Service) RunDrainer`, `(s *Service) runJob`, `(s *Service) execute` directly on `*Service`, using `s.resolve` and `s.d.*`. | **Medium:** Causes divergent `ClientFactory` vs. `NewClientForWorkspace` behavior (flagged in PR #1 review and still present in `d.external()` and `d.pusher()`). |
| **D3** | **Standalone `Puller` struct vs. `*Service` methods** | [`internal/app/twenty/pull.go:53`](internal/app/twenty/pull.go:53) defines `Puller` and `PullDeps` separately from `Service`, duplicating `claim`, `release`, and connection/settings lookups (`p.Deps.CRM.GetSettings` instead of `s.resolve`). | `hubspot/pull.go` and `pipedrive/pull.go` implement `RunPuller`, `pullAll`, `pullOrg`, `claim`, `release` directly on `*Service`. | **Low-Medium:** Acceptable if `Puller` is kept for testability, **but** `Service.initialPull` ([`internal/app/twenty/settings.go:160`](internal/app/twenty/settings.go:160)) and `Puller.pullOrgIsolated` ([`internal/app/twenty/pull.go:104`](internal/app/twenty/pull.go:104)) duplicate the Redis lock key `"pull:" + orgID.String()` and `Puller` bypasses `Service.clients` cache. |
| **D4** | **Package file naming & unused constants** | `twenty` has `api.go`, `objects.go`, `targets.go`, `envelopes.go`, `field_values.go`, `phones.go`, `metadata.go`, `verify.go`, `cutover.go`, `reconcile.go`, `mirror.go`, `integration.go`. Meanwhile `errTwentyCRMDisabled` was removed in `service.go` (good), but `errTargetUnavailable` uses `"twenty_target_unavailable"` while `hubspot`/`pipedrive` use `errNotConnected` (`"crm_not_connected"`). | `hubspot` and `pipedrive` keep HTTP transport in `client.go` (or `api.go` + `client.go`) and use `s.resolve` / `s.mustResolve` returning `crm_not_connected` when unconfigured. | **Low:** Keep `twentyrest` separation (architecturally sound), align `errTargetUnavailable` vs `crm_not_connected` semantics and consolidate redundant helpers (`str`, `firstNonEmpty`, `isNotFound`). |
| **D5** | **Duplicate helper functions (`isNotFound` vs `isTwentyNotFound`, `str`, `firstNonEmpty`)** | `internal/app/twenty/drain.go:276` defines `isNotFound`, while `activity.go:216` defines `str` and `firstNonEmpty` used across files; `webhook.go` uses inline `strings.TrimSpace`. | `hubspot` and `pipedrive` keep shared small helpers in `service.go` or `activity.go` without duplication. | **Low:** Minor hygiene. |
| **D6** | **Object/Kind string constants inconsistently applied** | `service.go:28-37` defines `kindContact`, `kindPerson`, `kindCompany`, `kindOpportunity`, `kindTask`, `kindNote`, `kindTaskTarget`, `kindNoteTarget`, **but** `drain.go:307,394,475,509`, `pull.go:792,837`, `imports.go:39,130`, `objects.go`, and `targets.go` still hardcode `"person"`, `"opportunity"`, `"task"`, `"note"`, `"company"`, `"task_target"`, `"note_target"`. | `hubspot` and `pipedrive` consistently use `models.CRMObject*` and package constants. | **Low:** Inconsistent use of newly introduced constants. |
| **D7** | **Inconsistent `FieldMap` key for owner (`"owner"` vs `"owner_id"`)** | `contacts.go:165` and `imports.go:214,243` check `firstNonEmpty(FieldMap["owner_id"], FieldMap["owner"])`, whereas `contacts.go:279` checks `readMapped("owner", "owner_id")` (reversed priority!). `models/crm_provider.go:279` allows both `"owner"` and `"owner_id"`. | `hubspot` and `pipedrive` have fixed provider owner properties and do not require `FieldMap["owner"]`, or use one canonical key. | **Medium:** Priority inversion between `contacts.go:165` (`owner_id` first) and `contacts.go:279` (`owner` first) causes inconsistent reads/writes if both are present. |

---

### B. Functional Bugs & Edge Cases Found During Audit

| ID | Location | Bug / Defect Description | Severity |
|---|---|---|---|
| **B1** | [`internal/app/twenty/activity.go:106-119`](internal/app/twenty/activity.go:106) vs [`internal/app/twenty/contacts.go:162-192`](internal/app/twenty/contacts.go:162) | **`replyOutcome` writes to `rec.LifecycleStage` / `rec.LeadStatus` BEFORE `client.UpdatePerson` succeeds, and if `UpsertContactRecord` fails it ignores the error (`_ = d.Repo.UpsertContactRecord(ctx, rec)`).** More importantly, if `cfg.LifecycleStage` is set in `PositiveReply` but `FieldMap["lifecycle_stage"]` is empty, `len(patch.CustomFields)` is 0 and it silently does nothing, whereas if `UpdatePerson` succeeds it ignores `UpsertContactRecord` errors. | **Medium** |
| **B2** | [`internal/app/twenty/activity.go:166`](internal/app/twenty/activity.go:166) & [`internal/app/twenty/drain.go:50,235,251,267,693`](internal/app/twenty/drain.go:50) | **`Drainer.external()` and `Drainer.pusher()` bypass `Drainer.ClientFactory`!** In PR #1 review (`service.go:112`), Kody flagged that `Drainer` bypassed the shared rate limiter / client cache. The fix added `Drainer.ClientFactory`, **but** `Drainer.external()` creates a fresh `CRMExternal` without `ClientFactory`, and `Drainer.pusher()` creates a fresh `PeoplePusher` without `ClientFactory`. Every `CRMJobPushDeal`, `CRMJobPushTask`, `CRMJobPushNote`, `CRMJobPushContact`, `CRMJobBackfill`, and `replyOutcome` deal creation bypasses `s.client` caching and creates a new HTTP client per job! | **High** |
| **B3** | [`internal/app/twenty/push.go:58-64`](internal/app/twenty/push.go:58) | **`CRMExternal.Active` vs `Service.Active`:** Because `Service` embeds `*CRMExternal`, `Service.Active` shadows `CRMExternal.Active`, **except** inside `Drainer.external()` where `CRMExternal.Active` is called directly. Both now do `GetSettings`, which is good, **but** if `CRMExternal` is folded into `Service` (or shares `s.client`), this split disappears. | **Medium** |
| **B4** | [`internal/app/twenty/push.go:499-528`](internal/app/twenty/push.go:499) & [`internal/app/twenty/push.go:718-746`](internal/app/twenty/push.go:718) | **`PushTaskCreate` only links `task.ContactID` (`TargetPersonID`) and ignores `task.DealID` (`TargetOpportunityID`)!** In `models.CRMTask`, a task can belong to a `ContactID`, a `DealID`, or both. `hubspot/push.go:347` and `pipedrive/push.go:342` link **both** contact and deal. `twenty/push.go` only creates a `taskTarget` for `task.ContactID` and drops `task.DealID`, even though `BuildTaskMirrorSet` ([`internal/app/twenty/mirror.go:271`](internal/app/twenty/mirror.go:271)) supports `kindOpportunity`! | **High** |
| **B5** | [`internal/app/twenty/push.go:325-427`](internal/app/twenty/push.go:325) & [`internal/app/twenty/push.go:538-626`](internal/app/twenty/push.go:538) | **`PushDealUpdate` and `PushTaskUpdate` never update `ContactID` or `DealID` associations!** `PushDealUpdate` ignores `upd.ContactID` and `upd.Status`/`upd.LostReason` (note: in `mirror.go:216`, `CUSTOMER` maps to `DealStatusWon`, but `PushDealUpdate` does not map `upd.Status == "won"` to `Stage = "CUSTOMER"` or handle `upd.ContactID` changes). `PushTaskUpdate` ignores `upd.ContactID` and `upd.DealID` changes. | **Medium** |
| **B6** | [`internal/app/twenty/push.go:667-688`](internal/app/twenty/push.go:667) & [`internal/app/twenty/push.go:436-455`](internal/app/twenty/push.go:436) & [`internal/app/twenty/push.go:772-788`](internal/app/twenty/push.go:772) | **`PushDealDelete`, `PushTasksDelete`, and `PushNoteDelete` never call `e.repo.DeleteLinkByLocal`!** Both `hubspot/push.go:304` and `pipedrive/push.go:286` delete the local `crm_external_links` row after deleting the remote record. Leaving stale `crm_external_links` rows causes `DecorateDeals` / `DecorateTasks` / `DecorateNotes` and `Push*Update` to reference deleted Twenty IDs! | **High** |
| **B7** | [`internal/app/twenty/push.go:538-626`](internal/app/twenty/push.go:538) | **`PushTaskUpdate` sends `TaskUpdate{Title: upd.Title}` even when `patch` has no Twenty-side fields** (e.g., if only `upd.Priority` or `upd.ContactID` was passed, `UpdateTask` is called with an empty `TaskUpdate{}`). | **Low** |
| **B8** | [`internal/app/twenty/pull.go:104-120`](internal/app/twenty/pull.go:104) & [`internal/app/twenty/settings.go:160-176`](internal/app/twenty/settings.go:160) | **`PullAll` (`pullOrgIsolated`) sets lock TTL `4*time.Minute` with context timeout `3*time.Minute`, while `initialPull` sets lock TTL `10*time.Minute` and uses the same key `"pull:" + orgID.String()`.** More critically, `PullAll` uses `defer p.release(context.Background(), key)` without checking if it owns the lock, and `initialPull` calls `s.puller.PullOrganization` without refreshing `s.d.Repo` or handling `s.puller == nil` guard (already checked at caller, but `initialPull` itself doesn't check `s.puller != nil`). | **Low** |
| **B9** | [`internal/app/twenty/pull.go:281-284`](internal/app/twenty/pull.go:281) & [`internal/app/twenty/pull.go:366,471,524,577,647,717`](internal/app/twenty/pull.go:366) | **Silent early exit on empty/unchanged `EndCursor` in secondary pulls (`pullCompanies`, `pullOpportunities`, `pullNotes`, `pullTasks`, `pullTaskTargets`, `pullNoteTargets`):** If `page.PageInfo.HasNextPage` is true and `EndCursor == ""` or `EndCursor == after`, those functions return `nil` instead of an error, leaving `cp.NextCursor` stuck or `CompletedThrough` un-updated! Meanwhile `PullOrganization` properly returns an error. Also, in `pullTaskTargets` / `pullNoteTargets`, `seenEdges` is only collected when `fullScan` (`after == ""`) is true; if a full scan hits `edgePullPageLimit` (50 pages = 5,000 edges), `HasNextPage` is true so `ArchiveStaleTwentyRelationLinksTx` is skipped, which is safe, **but** if `EndCursor == after` it silently returns `nil` without advancing or erroring. | **Medium** |
| **B10** | [`internal/app/twenty/pull.go:863-868`](internal/app/twenty/pull.go:863) & [`internal/app/twenty/mirror.go:91-107`](internal/app/twenty/mirror.go:91) | **N+1 `GetLinkByExternal` queries in `applyPeoplePageTx` and `BuildPeopleMirrorSet`:** Up to 100 `GetLinkByExternal` queries per page are executed inside `applyPeoplePageTx` while the checkpoint transaction is open! Should batch-lookup or use `tx` (or lookup links in one query). | **Medium** |
| **B11** | [`internal/app/twenty/pull.go:1002-1005`](internal/app/twenty/pull.go:1002) & [`internal/app/twenty/drain.go:345`](internal/app/twenty/drain.go:345) | **`syncMappedContactFields` passes `tx = nil` from `drain.go:345` (fine), but in `pull.go:895-920` `applyMappedPersonFields` overwrites `rec.Properties` on every pull, and `syncMappedContactFields` only handles `string` values in `person.RawFields[remoteField]` (`rawVal.(string)`).** If a custom field in Twenty is a number, boolean, or enum object, `syncMappedContactFields` silently ignores it, whereas `applyMappedPersonFields` uses `fmt.Sprint(raw)`. | **Medium** |
| **B12** | [`internal/app/twenty/contacts.go:17-59`](internal/app/twenty/contacts.go:17) | **`ContactView` does not expose `CompanyExternalID` / `CompanyName` / `CompanyDomain` or `OptedOut`**, unlike `hubspot/contacts.go:203` and `pipedrive/contacts.go:244`, even though `CRMContactRecord` and `CrmContactCard.tsx` render them (and `CrmContactCard.tsx:210` explicitly checks `crm.id === "twenty"` for `OptedOut`!). Also `applyMappedPersonFields` never sets `rec.OptedOut` from `FieldMap["opted_out"]`! So `CrmContactCard.tsx` never shows opt-out status for Twenty contacts! | **High** |
| **B13** | [`internal/app/twenty/drain.go:345-351`](internal/app/twenty/drain.go:345) & [`internal/app/twenty/pull.go:919-926`](internal/app/twenty/pull.go:919) | **`applyPersonExitRules` checks `settings.Config.ExitRules.OptedOut` and `LifecycleStages`, but `OptedOut` is never persisted to `rec.OptedOut` or `s.d.Suppress`!** In `hubspot/pull.go:629` and `pipedrive/pull.go:702`, opting out in the CRM also suppresses the recipient in Warmbly (`Suppressor.UpsertSuppressedRecipient`). In `twenty`, `Suppressor` is wired into `PullDeps` (`pull.go:30`), **never called anywhere in `twenty`!** | **High** |
| **B14** | [`internal/app/twenty/imports.go:242-265`](internal/app/twenty/imports.go:242) | **Bug in `SkipOtherOwners` filter:** `if len(mapped) > 0 { ... if r.ownerID != "" && !mapped[r.ownerID] { skip } }`. If a workspace has **zero** mapped owners (`len(mapped) == 0`), it skips filtering entirely instead of skipping contacts owned by unmapped external owners. Also, if `r.ownerID == ""` (unowned), it keeps it (acceptable, matches HubSpot/Pipedrive, but `len(mapped) > 0` bypasses the guard when no owners are mapped yet). | **Medium** |
| **B15** | [`internal/app/twenty/imports.go:184-193`](internal/app/twenty/imports.go:184) | **In `collectPeopleImport`, `total` is incremented BEFORE skipping (`missing_email`, `duplicate`, `suppressed`, `opted_out`, `lifecycle`),** which is fine for bounding API rows, **but** `SkipOtherOwners` and `SkipOpenDeals` do not populate `skipped` individual reasons consistently if `skipCounts` is used — actually `skipCounts` IS populated, so that's fine. However, `Import` writes CSV with columns `email, first_name, last_name, phone, job_title` — `job_title` is not a standard Warmbly contact column in `Contact` (`FirstName, LastName, Company, Phone`), check if `Importer` ignores `job_title` or maps it. | **Low** |
| **B16** | [`internal/app/twenty/settings.go:90-142`](internal/app/twenty/settings.go:90) & [`internal/app/twenty/cutover.go:149-205`](internal/app/twenty/cutover.go:149) | **In `UpdateSettings`, `cutover.Start` + `MarkReady` + `Activate` runs on every switch to Twenty, even if `row` had `SetupCompletedAt == nil` from an earlier partial switch:** Note that `CutoverService.Activate` ([`cutover.go:197`](internal/app/twenty/cutover.go:197)) sets `row.SetupCompletedAt = &now` if `row.SetupCompletedAt == nil`! That means **step 1 of `SetupWizard` ("Switch to Twenty") marks `setup_completed_at` as non-nil immediately**, whereas in `hubspot/settings.go` and `pipedrive/settings.go`, `SetupCompletedAt` is **only** set when `upd.CompleteSetup == true` (at the end of the wizard)! | **High** |
| **B17** | [`internal/app/twenty/webhook.go:172-204`](internal/app/twenty/webhook.go:172) | **Webhook signature verification:** `VerifyWebhook` computes HMAC using `secret := s.hookSecret(connID)` as the HMAC key, and signs `tsHeader + ":" + string(rawBody)`. Wait: what does Twenty actually send for webhook signatures? Twenty's `X-Twenty-Webhook-Signature` signs `timestamp:payload` using the webhook's `secret` — `VerifyWebhook` handles both `sha256=` prefix and raw hex, and both seconds and milliseconds for `X-Twenty-Webhook-Timestamp`. However, `acceptWebhookNonce` uses `context.Background()` with 2s timeout and falls back to an in-memory `nonceCache` on Redis error, which is safe. **One bug:** `Left` ([`webhook.go:146`](internal/app/twenty/webhook.go:146)) calls `s.client(ctx, orgID, connID)` AFTER `SwitchTwentyToNativeTx` may have blocked the target, which is fine since `s.client` doesn't check target state, **but** `s.client` calls `GetTwentyTarget` unnecessarily. | **Low** |
| **B18** | [`web/src/app/app/integrations/_crm/editors.tsx:597-601,663`](web/src/app/app/integrations/_crm/editors.tsx:597) | **Frontend copy drift in `ExitRulesEditor` and `GuardsEditor`:** When `crm.id === "twenty"`, `ExitRulesEditor` says `"They opt out of email in HubSpot"` / `"An unsubscribe recorded in HubSpot stops Warmbly too."` and `GuardsEditor` says `"Opted out of email in HubSpot"`! Because those ternaries only check `pd ? ... : ...` and fall back to HubSpot copy! | **High (UI Bug)** |
| **B19** | [`web/src/app/app/integrations/_crm/SetupWizard.tsx:159-164`](web/src/app/app/integrations/_crm/SetupWizard.tsx:159) | **Verify Kody PR #1 finding on `SetupWizard.tsx`:** Line 160 already checks `settings.connection_id && connections.some((c) => c.id === settings.connection_id)` — **fixed** in `e85cc4e4`. | **Verified Fixed** |

---

### C. Audit of All PR #1 Review Comments (`https://github.com/aurumorcom/warmbly/pull/1`)

Let's verify every single Kody review comment on PR #1 against the current workspace files:

1. **`internal/app/twenty/crm_mode.go:490` — `UpdateContactRecord` never calls `UpdatePerson` (`hasPatch` always false):**
   - **Status:** **FIXED** in [`internal/app/twenty/contacts.go:137-212`](internal/app/twenty/contacts.go:137).
   - **Audit note:** The fix works for `OwnerExternalID`, `LifecycleStage`, `LeadStatus`, **except** `contacts.go:165` checks `FieldMap["owner_id"]` then `FieldMap["owner"]` while `applyMappedPersonFields` (`contacts.go:279`) checks `"owner"` then `"owner_id"`. Reconcile order!
2. **`internal/app/twenty/envelopes.go:145-147` — Empty `errors: []` array rejected:**
   - **Status:** **FIXED** in [`internal/app/twenty/envelopes.go:140-152`](internal/app/twenty/envelopes.go:140) (`hasProviderErrors`).
3. **`internal/app/twenty/mirror.go:28` — `ArchivedEdges` never populated or applied:**
   - **Status:** **FIXED** in [`internal/app/twenty/mirror.go:23,41,467-474`](internal/app/twenty/mirror.go:23) and [`internal/app/twenty/drain.go:545-614`](internal/app/twenty/drain.go:545).
4. **`internal/app/twenty/mirror.go:383-387` — `ApplyMirrorSet` writes relation links outside tx:**
   - **Status:** **FIXED** in [`internal/app/twenty/mirror.go:462-474`](internal/app/twenty/mirror.go:462) (`UpsertTwentyRelationLinkTx`, `ArchiveTwentyRelationLinkTx`).
5. **`internal/app/twenty/contacts.go:70-78` — `RefreshContact` drops owner, lifecycle stage, lead status:**
   - **Status:** **FIXED** via `applyMappedPersonFields` ([`internal/app/twenty/contacts.go:82,241-284`](internal/app/twenty/contacts.go:82)).
6. **`internal/app/twenty/service.go:112-118` — `Drainer` webhook refresh bypasses shared rate limiter:**
   - **Status:** **PARTIALLY FIXED / STILL BROKEN IN OTHER DRAINER PATHS (B2 above).** `Drainer.ClientFactory` is wired and used in `refreshFromWebhook` and `replyOutcome`, **but** `Drainer.external()` and `Drainer.pusher()` still bypass `ClientFactory`!
7. **`internal/app/twenty/service.go:186-193` — Cached clients keep stale API keys after rotation:**
   - **Status:** **FIXED** via `credDigest` in [`internal/app/twenty/service.go:295,327-337`](internal/app/twenty/service.go:295).
8. **`internal/pkg/twentyrest/client.go:168-170` — Workspaces at same origin share one rate limit:**
   - **Status:** **FIXED** via `workspaceBudgetKey` + `NewForWorkspace` ([`internal/pkg/twentyrest/client.go:130,177`](internal/pkg/twentyrest/client.go:130)).
9. **`internal/app/twenty/contacts.go:238-246` — `RefreshContact` retains stale values for cleared mapped fields:**
   - **Status:** **FIXED** via `applyMapped` in [`internal/app/twenty/contacts.go:263-278`](internal/app/twenty/contacts.go:263).
10. **`internal/pkg/twentyrest/client.go:188-194` — Non-atomic INCR + EXPIRE:**
    - **Status:** **FIXED** via `l.rc.ReserveAttempt` ([`internal/pkg/twentyrest/client.go:188`](internal/pkg/twentyrest/client.go:188)).
11. **`internal/app/twenty/crm_external.go:65` — Same workspace gets separate budgets if using `ConnectionID`:**
    - **Status:** **FIXED** via `workspaceBudgetKey` ([`internal/app/twenty/service.go:300`](internal/app/twenty/service.go:300)).
12. **`internal/app/twenty/service.go:179-181` & `activity.go:26-31` — Stale settings cache drops events / queries settings before eligibility:**
    - **Status:** **FIXED** via `authoritativeProviderSelected` called after event switch checks ([`internal/app/twenty/activity.go:41,74`](internal/app/twenty/activity.go:41)).
13. **`internal/app/twenty/settings.go:117-123` & `105-118` — Non-atomic activation + concurrent update:**
    - **Status:** **FIXED** via `baselineUpdated` check + `ActivateTwentyCutoverTx` ([`internal/app/twenty/settings.go:52-56,126-134`](internal/app/twenty/settings.go:52)).
14. **`internal/app/twenty/twenty_test.go:508-517` — Test refreshes stale cache before `OnEvent`:**
    - **Status:** **FIXED** ([`internal/app/twenty/twenty_test.go:514-519`](internal/app/twenty/twenty_test.go:514)).
15. **`internal/app/twenty/service.go:138-145` — CRM writes fall back to native when target unavailable:**
    - **Status:** **FIXED** (`Active` checks `row.Provider == provider`, write guards enforce target readiness).
16. **`internal/app/twenty/service.go:159-164, 209-211, 299-301` — Unbounded settings and client caches:**
    - **Status:** **FIXED** (`maxCachedSettings = 1024`, `maxCachedClients = 256`, `clientIdleTTL = 15 * time.Minute`).
17. **`internal/app/twenty/pull.go:356-359` — Opportunity checkpoints advance after custom stage writes fail:**
    - **Status:** **FIXED** ([`internal/app/twenty/pull.go:389-424`](internal/app/twenty/pull.go:389)).
18. **`internal/pkg/twentyrest/client.go:185, 213-218` — Rate limiter deadline & ambiguous response-body errors:**
    - **Status:** **FIXED** ([`internal/pkg/twentyrest/client.go:213-224,253-264`](internal/pkg/twentyrest/client.go:213)).
19. **`web/src/app/app/integrations/_crm/SetupWizard.tsx:154-156` — Stale `connectionId` on switch:**
    - **Status:** **FIXED** ([`web/src/app/app/integrations/_crm/SetupWizard.tsx:159-164`](web/src/app/app/integrations/_crm/SetupWizard.tsx:159)).
20. **`internal/app/twenty/pull.go:251-252` — People page limit stalls secondary mirrors:**
    - **Status:** **FIXED** ([`internal/app/twenty/pull.go:281-283`](internal/app/twenty/pull.go:281)).
21. **`internal/app/twenty/pull.go:728-731` — Per-match `GetContactRecord` N+1 in `applyPeoplePageTx`:**
    - **Status:** **FIXED** for `GetContactRecord` via `GetContactRecordsByIDsTx`, **but** `GetLinkByExternal` N+1 still exists on line 864 (B10 above).
22. **`internal/app/twenty/drain.go:433-442` — Target-edge changes leave mirrored task/note stale:**
    - **Status:** **FIXED** via `reprojectTask` / `reprojectNote` ([`internal/app/twenty/drain.go:553-681`](internal/app/twenty/drain.go:553)).
23. **`internal/app/twenty/push.go:332-335` — `providerUserError` reloads target instead of using `activeClient`'s connection ID:**
    - **Status:** **FIXED** ([`internal/app/twenty/push.go:429-434`](internal/app/twenty/push.go:429)).

---

## 3. Complete File & Directory Structure (Reconciliation Target)

```
internal/
├── app/
│   ├── twenty/
│   │   ├── activity.go      (M) - Fix replyOutcome error handling & Drainer client factory usage
│   │   ├── contacts.go      (M) - Reconcile owner/owner_id priority, OptedOut/Company projection in ContactView & applyMappedPersonFields
│   │   ├── cutover.go       (M) - Do not stamp SetupCompletedAt during Step 1 switch unless requested
│   │   ├── drain.go         (M) - Fold into *Service methods (or route external/pusher through ClientFactory)
│   │   ├── imports.go       (M) - Fix SkipOtherOwners when len(mapped)==0; use kindPerson constant
│   │   ├── integration.go   (M) - Allow PeoplePusher to accept optional ClientFactory
│   │   ├── mirror.go        (M) - Map OptedOut on CRMContactRecord; use package constants consistently
│   │   ├── pull.go          (M) - Fix silent cursor stall in secondary pulls, add OptedOut suppression, batch external link lookup
│   │   ├── push.go          (M) - Fold CRMExternal into *Service (or share client cache), add DealID on taskTarget, delete links on Delete, handle DealStatusWon/ContactID updates
│   │   ├── service.go       (M) - Unify Service + CRMExternal, consolidate shared helpers
│   │   ├── settings.go      (M) - Remove duplicate pull lock race; preserve SetupCompletedAt behavior
│   │   └── twenty_test.go   (M) - Update tests for unified Service & add regression tests for B1-B16
│   └── integration/
│       └── push.go          (M) - (No signature change needed if PeoplePusher keeps PushContact)
web/
└── src/
    └── app/
        └── app/
            └── integrations/
                └── _crm/
                    └── editors.tsx (M) - Fix Twenty copy in ExitRulesEditor and GuardsEditor (replace HubSpot fallback)
```

---

## 4. System-Wide Impact Analysis

1. **Consumer & Backend Wiring (`cmd/backend/main.go`, `cmd/consumer/main.go`):**
   - Both mains construct `twentyService := twenty.New(twenty.Deps{...})` and pass `twentyService` to `crmmode.New(...)`, `crmService.AddExternal(...)`, `webhookService.WireRecordSink(twentyService.OnEvent)`, and `twentyService.PeoplePusher()`.
   - Folding `CRMExternal` methods onto `*Service` (removing the embedded `*CRMExternal` field or keeping `Service` implementing `crm.External` directly) **preserves 100% of external signatures** in `cmd/backend/main.go` and `cmd/consumer/main.go` with zero caller changes!
2. **CRM Mode & Native Fallback (`internal/app/crm/service.go`, `internal/app/crmmode/registry.go`):**
   - `Service.Active` continues returning `true` whenever `row.Provider == provider` (authoritative DB read) so blocked/disconnected targets fail closed inside `Service.mustResolve` / `Service.activeClient` instead of falling back to native CRM.
3. **Database & Org Transfer (`internal/infrastructure/db/migrations/`, `internal/app/orgtransfer/spec.go`):**
   - No schema changes required. `crm_contact_records.opted_out` and `crm_external_links` already exist.
4. **Dashboard UI (`web/src/app/app/integrations/_crm/editors.tsx`):**
   - Fixes user-visible copy where Twenty workspaces currently see `"HubSpot"` labels in **Exit rules** and **Enrollment guards**.

---

## 5. File-by-File Logical Blueprint

### 1. `internal/app/twenty/service.go` & `internal/app/twenty/push.go` (Unify `CRMExternal` into `*Service` + Fix Push Bugs B2, B3, B4, B5, B6, B7)
- **Purpose:** Align `twenty` with `hubspot` and `pipedrive` so `*Service` directly implements `crm.External`, `crmmode.Provider`, and owns the client cache, rate limiter, and realtime publisher.
- **Step-by-Step Logic:**
  1. **Unify `CRMExternal` onto `*Service`:**
     - Remove `CRMExternal` struct embedding from `Service` (or keep `NewCRMExternal` only if tests construct it directly — check `twenty_test.go:1505` which calls `NewCRMExternal`; if kept for backward compatibility in tests, delegate `CRMExternal` to `Service` or update `twenty_test.go:1505` to `New(Deps{...})`). Keeping `CRMExternal` as a thin type alias or updating the 1 test call in `twenty_test.go` to `New(Deps{...})` is cleaner and eliminates the split completely.
     - Move `PushDealCreate`, `PushDealUpdate`, `PushDealDelete`, `PushTaskCreate`, `PushTaskUpdate`, `PushTasksBulk`, `PushTasksDelete`, `PushNoteCreate`, `PushNoteUpdate`, `PushNoteDelete`, `TaskTypes`, `DecorateDeals`, `DecorateTasks`, `DecorateNotes`, `DecoratePipelines`, `PipelinesManaged`, `TaskTypesManaged` onto `*Service`.
     - Replace `e.activeClient(ctx, orgID)` with `s.selectedClient(ctx, orgID)` (which uses `s.mustResolve` -> `s.clientWithTarget` -> cached `*orgClient` with `credDigest` and `workspaceBudgetKey`).
     - Replace `e.notify(...)` with `s.notify(...)` using `s.d.Realtime`.
     - Replace `e.providerUserError(...)` with `userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, err)`.
  2. **Fix `PushTaskCreate` (B4):**
     - After `runDurableCreate` creates the task (`createdID`), check **both** `task.ContactID` (`kindPerson`) **and** `task.DealID` (`kindOpportunity`).
     - For `task.DealID != nil`: resolve `link` via `GetLinkByLocal(ctx, orgID, provider, models.CRMObjectDeal, *task.DealID)`. If linked to a valid UUID `did`, check `ListTwentyRelationLinks` for `(kindTaskTarget, createdID)` where `TargetKind == kindOpportunity && TargetRemoteID == did`. If absent, call `client.CreateTaskTarget(ctx, TaskTarget{TaskID: createdID, TargetOpportunityID: &did})` and persist `UpsertTwentyRelationLink`.
  3. **Fix `PushDealUpdate` (B5):**
     - Handle `upd.ContactID != nil` (if `link` exists for `kindContact`, set `patch.PointOfContact`).
     - Handle `upd.Status != nil` when `*upd.Status == string(models.DealStatusWon)`: if `patch.Stage == nil`, resolve the `"CUSTOMER"` stage (or check `stageMap`) and set `patch.Stage` so marking a deal Won in Warmbly updates Twenty's stage.
     - Only call `client.UpdateOpportunity` when at least one patch field is non-nil (avoid empty PATCH).
  4. **Fix `PushTaskUpdate` (B5, B7):**
     - Only call `client.UpdateTask` if `patch.Title != nil || patch.Body != nil || patch.DueAt != nil || patch.AssigneeID != nil || patch.Status != nil`.
     - If `upd.ContactID != nil` or `upd.DealID != nil` changed, reconcile the corresponding `taskTarget` edge (`CreateTaskTarget` + `UpsertTwentyRelationLink`).
  5. **Fix `PushDealDelete`, `PushTasksDelete`, `PushNoteDelete` (B6):**
     - After `client.DeleteOpportunity` / `client.DeleteTask` / `client.DeleteNote` succeeds, call `_ = s.d.Repo.DeleteLinkByLocal(ctx, orgID, provider, objectType, id)` (matching `hubspot/push.go:304` and `pipedrive/push.go:286`).

### 2. `internal/app/twenty/drain.go` & `internal/app/twenty/activity.go` (Unify `Drainer` onto `*Service` + Fix B1, B2)
- **Purpose:** Align `drain.go` with `hubspot/drain.go` and `pipedrive/drain.go` so `Drainer` runs on `*Service` and every outbox job uses `s.client` (with cache + shared Redis rate limiter).
- **Step-by-Step Logic:**
  1. Move `RunDrainer`, `runJob`, `retryOrFailJob`, `classify`, `execute`, `refreshFromWebhook`, `reprojectTask`, `reprojectNote`, `backfill`, and `replyOutcome` onto `*Service` (removing the duplicate `Drainer` struct, `d.external()`, and `d.pusher()`).
  2. In `Service.New`: remove `s.drainer` field; `Service.RunDrainer(ctx)` executes directly on `s`.
  3. In `execute` (`CRMJobPushContact`): use `s.PeoplePusher().PushContact(...)` with `ClientFactory` wired to `s.client` so it uses the cached, rate-limited client.
  4. In `replyOutcome` (B1):
     - Do not mutate `rec.LifecycleStage` / `rec.LeadStatus` before `client.UpdatePerson` succeeds; apply via `applyMappedPersonFields` from the returned `person` after `UpdatePerson`.
     - Check and return error from `s.d.Repo.UpsertContactRecord(ctx, rec)` instead of discarding it (`_ = ...`).
  5. Consolidate `isNotFound` (`drain.go:276`) and `str` / `firstNonEmpty` (`activity.go`) into one place (`service.go`).

### 3. `internal/app/twenty/contacts.go` (Fix D7, B12)
- **Purpose:** Reconcile `FieldMap` owner key priority, and project `OptedOut` + `CompanyName`/`CompanyDomain` in `applyMappedPersonFields` and `ContactView`.
- **Step-by-Step Logic:**
  1. Standardize owner field lookup order across `contacts.go` and `imports.go` to `owner`, then `owner_id` (matching `crmMappedMetaFields` order in `models/crm_provider.go:279`).
  2. In `applyMappedPersonFields(rec, settings, person)`:
     - When `settings != nil` and `optProp := strings.TrimSpace(settings.Config.FieldMap["opted_out"])` is non-empty and `person.RawFields != nil`: if `raw, present := person.RawFields[optProp]; present`, set `rec.OptedOut` to `true` if boolean `true` or `"true"`/`"1"`, and `false` if boolean `false`/`nil`/`"false"`.
     - If `person.CompanyID != nil && *person.CompanyID != uuid.Nil`, set `rec.CompanyExternalID = person.CompanyID.String()`.
  3. In `ContactView`:
     - Populate `view.OptedOut = rec.OptedOut`.
     - Populate `view.CompanyName = rec.CompanyName` and `view.CompanyDomain = rec.CompanyDomain` (or resolve from `company` link in `crm_external_links` when `rec.CompanyExternalID != ""` and `rec.CompanyName == ""`).

### 4. `internal/app/twenty/pull.go` & `internal/app/twenty/mirror.go` (Fix B8, B9, B10, B11, B13)
- **Purpose:** Fix silent cursor stalls, N+1 link queries, non-string custom field sync, and opt-out suppression.
- **Step-by-Step Logic:**
  1. **Secondary pull cursor errors (B9):** In `pullCompanies`, `pullOpportunities`, `pullNotes`, `pullTasks`, `pullTaskTargets`, `pullNoteTargets`, when `page.PageInfo.HasNextPage` is true and `(page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == after)`, return an explicit `errors.New("Twenty ... cursor did not advance")` instead of `return nil`.
  2. **Batch external link lookup (B10):** Add/use a batch lookup or in-tx lookup in `applyPeoplePageTx` and `BuildPeopleMirrorSet` (or if no batch method exists on `CRMProviderRepository`, add `LinksForExternal(ctx, orgID, provider, objectType, externalIDs []string) (map[string]models.CRMExternalLink, error)` in `pg_crm_provider.go` so 100 People take 1 SQL query instead of 100!).
  3. **Custom field type formatting in `syncMappedContactFields` (B11):** Support `float64`, `int64`, `bool` in `person.RawFields[remoteField]` via `fmt.Sprint(rawVal)` instead of only `rawVal.(string)`.
  4. **Opt-out suppression (B13):** Wire `Suppressor.UpsertSuppressedRecipient` (add `UpsertSuppressedRecipient(ctx context.Context, entry *models.SuppressedRecipient) error` to `Suppressor` interface in `service.go` — `advancedRepository` already implements it for `hubspot` and `pipedrive`!). In `applyPersonExitRules`, when `settings.Config.ExitRules.OptedOut && rec != nil && rec.OptedOut`, call `HoldLeadEverywhere` **and** `UpsertSuppressedRecipient` (matching `hubspot/pull.go:664` and `pipedrive/pull.go:743`).

### 5. `internal/app/twenty/cutover.go` & `internal/app/twenty/settings.go` (Fix B16)
- **Purpose:** Preserve `SetupCompletedAt` semantics so Step 1 of `SetupWizard` does not prematurely mark setup as complete.
- **Step-by-Step Logic:**
  1. In `CutoverService.Activate` (`cutover.go:197`): remove the unconditional `if row.SetupCompletedAt == nil { now := time.Now().UTC(); row.SetupCompletedAt = &now }` when `desired` is provided. Only stamp `SetupCompletedAt` when `upd.CompleteSetup == true` in `UpdateSettings` (matching `hubspot/settings.go:130` and `pipedrive/settings.go:128`).
  2. In `settings.go`: ensure `Service.initialPull` checks `s.puller != nil` (or `s.PullOrganization`) safely.

### 6. `internal/app/twenty/imports.go` (Fix B14)
- **Purpose:** Ensure `SkipOtherOwners` does not silently disable itself when no owners are mapped.
- **Step-by-Step Logic:**
  1. In `collectPeopleImport` (`imports.go:242-265`): remove the `if len(mapped) > 0` guard around the loop so that if `SkipOtherOwners` is enabled and a contact has a non-empty `r.ownerID` that is not in `mapped`, it is skipped with `"other_owner"` even if `mapped` is empty.

### 7. `web/src/app/app/integrations/_crm/editors.tsx` (Fix B18)
- **Purpose:** Fix Twenty UI copy in `ExitRulesEditor` and `GuardsEditor` where HubSpot text was shown as fallback.
- **Step-by-Step Logic:**
  1. In `ExitRulesEditor` (`editors.tsx:597-602`): add `const tw = crm.id === "twenty";` and branch `title` and `description`:
     - `tw`: `"They opt out of email in Twenty"` / `"An opt-out recorded in Twenty stops Warmbly too."`
  2. In `GuardsEditor` (`editors.tsx:663`): add `const tw = crm.id === "twenty";` and branch `title`:
     - `tw`: `"Opted out of email in Twenty"`

---

## 6. Refactoring Plan (Current State -> Required Refactor -> Impact)

| File | Current State | Required Refactor | Impact on Other Files |
|---|---|---|---|
| `internal/app/twenty/push.go`, `service.go`, `drain.go` | `CRMExternal` and `Drainer` are separate structs with duplicate `Repo`/`Connections`/`Cache` fields and ad-hoc client creation. | Move `CRMExternal` and `Drainer` methods onto `*Service`; keep `NewCRMExternal` only if needed or update `twenty_test.go`. | `cmd/backend/main.go` and `cmd/consumer/main.go` require **zero** changes because `*Service` already implements `crm.External` and `crmmode.Provider`. |
| `internal/repository/pg_crm_provider.go` | Only `GetLinkByExternal` (single) exists. | Add `LinksForExternal(ctx, orgID, provider, objectType, externalIDs []string) (map[string]models.CRMExternalLink, error)`. | `internal/app/twenty/pull.go` and `mirror.go` batch-load links; mock repos in `pull_test.go` and `twenty_test.go` add the stub method. |

---

## 7. Comprehensive Testing Plan

*(Note: Per `AGENTS.md`, tests run strictly offline without Postgres/Redis using in-memory repository mocks and `httptest.NewTLSServer` + `twentyrest.NewForTest`.)*

### Unit Tests (`internal/app/twenty/twenty_test.go`)
1. **`TestDrainerUsesSharedClientFactory`:** Verify `CRMJobPushDeal`, `CRMJobPushTask`, `CRMJobPushNote`, `CRMJobPushContact`, and `CRMJobBackfill` all route through `s.client` / `ClientFactory` instead of bypassing the rate limiter.
2. **`TestPushTaskCreateLinksBothContactAndDeal`:** Verify `PushTaskCreate` with both `ContactID` and `DealID` creates both `taskTarget` edges (`targetPersonId` and `targetOpportunityId`) and persists both in `twenty_relation_links`.
3. **`TestPushDeletesRemoveExternalLinks`:** Verify `PushDealDelete`, `PushTasksDelete`, and `PushNoteDelete` call `DeleteLinkByLocal` after Twenty confirms deletion.
4. **`TestApplyMappedPersonFieldsExtractsOptedOut`:** Verify `FieldMap["opted_out"]` sets `rec.OptedOut` on true/false/null and `ContactView` returns `OptedOut: true` and company fields.
5. **`TestSecondaryPullErrorsOnStalledCursor`:** Verify `pullCompanies` / `pullOpportunities` / `pullTasks` / `pullNotes` return an error when `HasNextPage == true` and `EndCursor == after` or `""`.
6. **`TestUpdateSettingsSwitchDoesNotStampSetupCompletedAt`:** Verify switching to Twenty without `CompleteSetup: true` leaves `SetupCompletedAt == nil`.
7. **`TestSkipOtherOwnersFiltersWhenZeroOwnersMapped`:** Verify `PreviewImport` with `SkipOtherOwners: true` skips contacts with an `ownerID` even when `ListOwners` returns zero mapped users.

### Verification Gates
- Run `gofmt -w internal/ cmd/` and verify `gofmt -l ./...` is empty.
- Run `go test ./internal/app/twenty/... ./internal/pkg/twentyrest/... ./internal/app/integration/...`.
- Run `make lint` (includes `make check-migrations`).
- Run `pnpm typecheck` and `pnpm lint` in `web/`.

---

## 8. Workflow Diagram

```mermaid
flowchart TD
    A[Backend / Consumer Event or API Call] --> B[twenty.Service]
    B --> C{Target & Creds Ready?}
    C -- No --> D[Fail Closed: twenty_target_unavailable]
    C -- Yes --> E[s.clientWithTarget via credDigest + workspaceBudgetKey]
    E --> F[twentyrest.Client with Redis Rate Limiter]
    F --> G[Twenty Self-Host REST API]
    B --> H[Outbox Drainer & 5m Puller on *Service]
    H --> E
    H --> I[Batch LinksForExternal + GetContactRecordsByIDsTx]
    I --> J[Atomic Checkpoint Tx: ApplyMirrorSet + OptedOut Suppression]
```
