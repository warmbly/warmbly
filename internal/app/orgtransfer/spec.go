package orgtransfer

import (
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// KeyDomain names which key a sealed column was encrypted under. Warmbly has
// two, and an archive that confuses them produces mailboxes that authenticate
// against nothing:
//
//   - the instance credential key (CREDENTIALS_ENCRYPTION_KEY) seals webhook
//     secrets and the instance's own credentials
//   - the per-organization DEK seals org assets, because the DEK is what the
//     KMS actually wraps
//   - mailbox credentials are sealed under either, per value (KeyDomainMailbox)
//
// Both are instance-local, so both have to be opened at export and re-sealed
// against the destination's own keys at import.
type KeyDomain uint8

const (
	// KeyDomainNone marks a column that is not ciphertext.
	KeyDomainNone KeyDomain = iota
	// KeyDomainInstance is the CREDENTIALS_ENCRYPTION_KEY AES-GCM encrypter.
	KeyDomainInstance
	// KeyDomainOrgDEK is the per-organization data encryption key.
	KeyDomainOrgDEK
	// KeyDomainMailbox is a mailbox credential in any mailcred format; its table names the mailbox in email_account_id.
	KeyDomainMailbox
)

// BlobKind says how to get an object key out of a column's value.
type BlobKind uint8

const (
	// BlobKindKey means the column holds the object key verbatim.
	BlobKindKey BlobKind = iota
	// BlobKindPublicURL means the column holds a browser-loadable URL that the
	// key can be recovered from. Avatars are stored as URLs because that is
	// what the dashboard renders, and the two storage backends build them
	// differently, so the key is recovered by locating its known prefix.
	BlobKindPublicURL
)

// BlobColumn is one column whose object travels with the archive.
type BlobColumn struct {
	Column string
	Kind   BlobKind
}

// SecretColumn is one encrypted-at-rest column.
type SecretColumn struct {
	Column string
	Domain KeyDomain
	// Guard, when set, names a boolean column that must be true for this
	// column to hold ciphertext. email_tasks predates unconditional sealing,
	// so its rows carry a flag rather than a format that can be sniffed.
	Guard string
	// PlaintextPrefix marks a value still stored in the clear from before sealing; it travels as is.
	PlaintextPrefix string
	// Plaintext names a column still written in the clear beside this one for the previous release.
	// It never travels: it stands in for this column on a row not yet sealed, and is rebuilt from it on import.
	Plaintext string
	// Digest names a lookup column holding repository.InboundSecretDigest of the value; rebuilt on import, never exported.
	Digest string
}

// JSONColumnExclusion names instance-local keys inside a stored JSON envelope.
type JSONColumnExclusion struct {
	Column string
	Keys   []string
}

// Table is one exported relation and the policy for moving it.
type Table struct {
	Name  string
	Group models.OrgDataGroup

	// Scope is the WHERE fragment selecting this table's rows for one
	// organization. $1 is the organization id.
	Scope string

	// Owner selects every row the organization owns, when that is wider than
	// what Scope exports. Empty means Scope. $1 is the organization id.
	Owner string

	// PartnerRefs are columns that legitimately name another workspace's row: a
	// warmup partner, a placement seed or a third-party app. The import's
	// ownership check skips them, and where this instance has no such row the
	// reference is cleared or its row skipped, as the foreign key would on delete.
	PartnerRefs []string

	// SkipWithout are columns naming a row the import may have skipped over a
	// partner reference; a row without its target is skipped too. Unlike
	// PartnerRefs, a target that exists must belong to this workspace.
	SkipWithout []string

	// Secrets are columns holding ciphertext that must be re-keyed.
	Secrets []SecretColumn

	// Blobs are columns pointing at an object whose bytes travel alongside
	// the rows.
	Blobs []BlobColumn

	// ExcludeOnExport omits instance-local columns from rows and the manifest.
	ExcludeOnExport []string

	// ExcludeJSONOnExport strips only named keys within registered JSON envelopes.
	ExcludeJSONOnExport []JSONColumnExclusion

	// ResetOnImport are columns left out of the insert because they name
	// something that exists only on the source instance: a queue handle, a
	// health counter, a last-seen timestamp. Omitting them is what makes the
	// destination's own column default apply, which is the only reset that
	// works for a NOT NULL column (writing NULL into one aborts the import).
	ResetOnImport []string

	// ResetOnOverwrite also defaults reset columns when replacing destination rows.
	ResetOnOverwrite bool
	// ResetColumnsOnOverwrite applies only selected instance-local defaults.
	ResetColumnsOnOverwrite []string

	// InvalidateOnImport resets derived relations only for rows actually written.
	InvalidateOnImport []repository.ImportInvalidation

	// ImportSkip exports the table for the record but never writes it back.
	ImportSkip bool

	// Note explains a non-obvious policy choice; surfaced in the docs table.
	Note string
}

// derivedColumns are the columns rebuilt from a sealed one on import, which never travel.
func (t *Table) derivedColumns() []string {
	var out []string
	for _, sc := range t.Secrets {
		for _, c := range []string{sc.Plaintext, sc.Digest} {
			if c != "" {
				out = append(out, c)
			}
		}
	}
	return out
}

// OwnerScope is the WHERE fragment deciding whether an existing row belongs to
// the organization, which an import checks before writing or referencing it.
func (t *Table) OwnerScope() string {
	if t.Owner != "" {
		return t.Owner
	}
	return t.Scope
}

const mailboxBodiesTable = "mailbox_message_bodies"
const suppressionLiftsTable = "suppression_lifts"

// Scope fragments. Written as subqueries rather than joins so every scope is a
// plain WHERE clause and the reader can stay a single generic SELECT.
const (
	scopeOrg       = `organization_id = $1`
	scopeOrgAlt    = `org_id = $1`
	orgMailboxes   = `(SELECT id FROM email_accounts WHERE organization_id = $1)`
	orgCampaigns   = `(SELECT id FROM campaigns WHERE organization_id = $1)`
	orgContacts    = `(SELECT id FROM contacts WHERE organization_id = $1)`
	orgTasks       = `(SELECT id FROM tasks WHERE email_account_id IN ` + orgMailboxes + ` AND task_type <> 'placement')`
	orgPipelines   = `(SELECT id FROM pipelines WHERE organization_id = $1)`
	orgInvitations = `(SELECT id FROM organization_invitations WHERE organization_id = $1)`
	orgTeams       = `(SELECT id FROM teams WHERE organization_id = $1)`
	orgAPIKeys     = `(SELECT id FROM api_keys WHERE organization_id = $1)`
	orgSessions    = `(SELECT id FROM agent_sessions WHERE org_id = $1)`
	orgPlacements  = `(SELECT id FROM placement_tests WHERE organization_id = $1)`
)

// Tables is every relation an archive carries, in dependency order. Import
// applies them top to bottom, so a table must never appear before something it
// references. Export order does not matter but follows the same list so the
// archive reads in a sensible order when someone unzips it.
//
// The organizations row itself is not here: it is written into the manifest and
// merged onto the destination workspace rather than inserted as a row.
var Tables = []Table{
	// ---------- core: the workspace itself ----------
	{
		Name: "organization_acquisition", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
		Note:  "Where the workspace came from, recorded once at signup. It travels because it is the workspace's own record; the destination never rewrites it.",
	},
	{
		Name: "organization_roles", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
		Note:  "Matched to destination roles by name, since every workspace starts with its own Admin, Manager and Viewer.",
	},
	{
		Name: "mailbox_import_mappings", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
		Note:  "Column mappings the workspace confirmed for its mailbox imports, keyed by header set, so the same file maps itself on the destination too.",
	},
	{
		Name: "organization_members", Group: models.OrgDataGroupCore,
		Scope:         scopeOrg,
		ResetOnImport: []string{"via_agency_id"},
		Note:          "Members are matched to destination accounts by email; unknown emails become invitations.",
	},
	{
		Name: "organization_member_roles", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
	},
	{
		Name: "organization_invitations", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
	},
	{
		Name: "organization_invitation_roles", Group: models.OrgDataGroupCore,
		Scope: `invitation_id IN ` + orgInvitations,
	},
	{
		Name: "teams", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
	},
	{
		Name: "team_members", Group: models.OrgDataGroupCore,
		Scope: `team_id IN ` + orgTeams,
	},
	{
		Name: "mailbox_vendor_connections", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
		Secrets: []SecretColumn{
			{Column: "credentials", Domain: KeyDomainOrgDEK},
		},
		// An agency's account lives on the instance that holds the agency, and its key was never in this row:
		// the connection arrives as the workspace's own, waiting for a key.
		ResetOnImport:           []string{"agency_connection_id"},
		ResetColumnsOnOverwrite: []string{"agency_connection_id"},
		Note:                    "Inbox vendor accounts (InboxKit, Zapmail, ...) the workspace imports from. Above email_accounts, whose vendor_connection_id names them. A connection made from an agency's account holds no key, so it travels without one.",
	},
	{
		Name: "graphkit_auto_add_exclusions", Group: models.OrgDataGroupCore,
		Scope: `connection_id IN (SELECT id FROM mailbox_vendor_connections WHERE organization_id = $1)`,
		Note:  "GraphKit mailboxes explicitly disconnected from this workspace stay out of automatic imports.",
	},
	{
		Name: "mailbox_domain_grants", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
		// A grant is recorded only after the workspace proves the domain or
		// tenant on this instance; a row from an archive proves nothing.
		ImportSkip: true,
		Note:       "Google Workspace and Microsoft 365 administrator grants. Made again on the destination, where connecting the domain's users relinks the mailboxes that arrived.",
	},
	{
		Name: "domain_redirects", Group: models.OrgDataGroupCore,
		// A row Cloud serves for a linked instance belongs to that link, which does not travel.
		Scope: `organization_id = $1 AND linked_instance_id IS NULL`,
		Owner: scopeOrg,
		// DNS points at the source (or at Cloud for it) until moved, so the destination serves it itself once its own check passes.
		ResetOnImport: []string{"verified", "verified_at", "last_checked_at", "last_error", "served_by", "remote_host", "remote_records",
			"linked_instance_id", "cloud_link_instance_id", "reach_status", "reach_hint", "reach_detail", "reach_proxy", "reach_checked_at"},
		Note: "Sending domains whose root redirects to the workspace's website. The destination lists its own TXT value, derived from its secret and the new workspace, and verifies once it is published. A redirect Warmbly Cloud served for the source arrives served by the destination.",
	},
	{
		Name: "email_accounts", Group: models.OrgDataGroupCore,
		Scope:                   scopeOrg,
		ExcludeOnExport:         []string{"transport_generation"},
		ResetColumnsOnOverwrite: []string{"transport_generation", "activated_at"},
		InvalidateOnImport: []repository.ImportInvalidation{{
			Table: "email_account_transport_recovery", Column: "email_account_id", Key: "id",
			LockNamespaces: []int64{repository.SendResultMailboxLockNamespace, repository.MailTransportLockNamespace},
		}},
		// Send cooldowns and recovery holds travel as mailbox columns; never reset them.
		// Worker placement is a property of the instance the mailbox runs on,
		// never of the mailbox. The destination assigns its own.
		//
		// The domain-authentication verdict itself travels: it is a fact about
		// public DNS and reads the same anywhere. Its two TIMESTAMPS do not.
		// auth_checked_at is this instance's sweep checkpoint, and
		// auth_failing_since is the clock the send gate measures its grace
		// window against, so importing them would let a destination gate a
		// mailbox on an observation it never made. Cleared, the mailbox sorts
		// to the head of the destination's own sweep (NULLS FIRST) and cannot
		// be blocked until that sweep confirms the failure itself.
		// cold_ramp_started_at is the same shape of claim: it RAISES a
		// mailbox's cold ceiling, and the destination never watched it send.
		// Cleared, the mailbox re-graduates from its warmup-maturity band,
		// which costs a few days and is the safe direction to be wrong in.
		// send_lifecycle is this instance's operational decision about a
		// mailbox it watched send. Importing "resting" would silence a mailbox
		// on the destination for a reason nothing there observed; importing
		// "active" would assert readiness the destination has not seen.
		// seed_scope is the operator's choice of test inboxes on this
		// instance; an archive must not add mailboxes to another instance's
		// seed panel.
		// avatar_checked_at is this instance's photo sweep checkpoint; the photo travels.
		// A tracking host is verified per instance and per workspace, so the
		// destination's own sweep verifies it again.
		// send_claimed_at is this instance's per-send gap lock.
		// previous_worker_id and worker_released_at name a worker on this instance.
		// signin_switch_* is this instance's vendor reconnect attempt; the destination makes its own.
		// activated_at restarts so the destination's unreachable sweep measures only its own connection attempts.
		// warmup_top_admitted_at is a Premium pool slot on this instance; the destination grants its own.
		ResetOnImport: []string{
			"transport_generation", "activated_at",
			"worker_id", "auth_checked_at", "auth_failing_since", "cold_ramp_started_at",
			"send_lifecycle", "send_lifecycle_since", "send_lifecycle_reason", "seed_scope",
			"advisor_cold_cap", "advisor_cold_since", "advisor_cold_reason",
			"avatar_checked_at", "tracking_domain_verified", "tracking_domain_verified_at",
			"send_claimed_at", "previous_worker_id", "worker_released_at",
			"signin_switch_state", "signin_switch_at", "signin_switch_message", "signin_switch_automatic",
			"warmup_top_admitted_at",
		},
		Blobs: []BlobColumn{{Column: "avatar_url", Kind: BlobKindPublicURL}},
	},
	{
		// Below organization_members and email_accounts, which it references.
		Name: "organization_member_mailbox_access", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
		Note:  "The mailboxes a restricted member is granted. The member's scope travels on organization_members.",
	},
	{
		Name: "email_accounts_smtp_imap", Group: models.OrgDataGroupCore,
		Scope:              `email_account_id IN ` + orgMailboxes,
		InvalidateOnImport: mailboxCredentialInvalidations(),
		Secrets: []SecretColumn{
			{Column: "smtp_host", Domain: KeyDomainMailbox},
			{Column: "smtp_user", Domain: KeyDomainMailbox},
			{Column: "smtp_password", Domain: KeyDomainMailbox},
			{Column: "imap_host", Domain: KeyDomainMailbox},
			{Column: "imap_user", Domain: KeyDomainMailbox},
			{Column: "imap_password", Domain: KeyDomainMailbox},
		},
	},
	{
		Name: "organization_oauth_apps", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
		Secrets: []SecretColumn{
			{Column: "client_secret", Domain: KeyDomainOrgDEK},
		},
		Note: "The workspace's own Google and Microsoft OAuth clients. They travel because the mailboxes they signed in can only be refreshed by them; the destination's callback must be registered on each client before new sign-ins work there.",
	},
	{
		Name: "email_accounts_oauth", Group: models.OrgDataGroupCore,
		Scope:              `email_account_id IN ` + orgMailboxes,
		InvalidateOnImport: mailboxCredentialInvalidations(),
		Secrets: []SecretColumn{
			{Column: "access_token", Domain: KeyDomainMailbox},
			{Column: "refresh_token", Domain: KeyDomainMailbox},
		},
	},
	{
		Name: "email_account_behavior", Group: models.OrgDataGroupCore,
		Scope: `email_account_id IN ` + orgMailboxes,
	},
	{
		Name: "cloud_managed_consents", Group: models.OrgDataGroupCore, Scope: scopeOrg,
		ResetOnImport: []string{"instance_id", "remote_id", "session_hash", "cloud_account_id", "planned_account_id"},
		Note:          "Managed consent history and restrictions travel; process-local session and link handles reset and cannot authorize a destination.",
	},
	{
		Name: "pool_link_managed_operations", Group: models.OrgDataGroupCore, Scope: scopeOrg,
		ResetOnImport: []string{"instance_id", "remote_id", "session_hash", "planned_account_id", "activation_pending"},
		Note:          "Cloud consent history travels without a live instance or resumable OAuth operation.",
	},
	{
		// Below organization_members: updated_by names a member.
		Name: "workspace_brands", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
		Note:  "The workspace's own brand travels with its logo; a brand inherited from an agency does not, because the agency link stays on the source instance.",
		Blobs: []BlobColumn{{Column: "logo_url", Kind: BlobKindPublicURL}},
	},
	{
		// Below organization_members: user_id names the creator, and the
		// importer needs that row present or it blanks the attribution.
		Name: "tags", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
		Note:  "The whole tag registry travels, including tags nothing is filed under yet.",
	},
	{
		Name: "email_tags", Group: models.OrgDataGroupCore,
		Scope: `email_id IN ` + orgMailboxes,
	},
	{
		Name: "api_keys", Group: models.OrgDataGroupCore,
		Scope:         scopeOrg,
		ResetOnImport: []string{"last_used_at", "last_request_ip"},
		Note:          "Only the key hash travels, so existing keys keep working after the move without the secret ever leaving the source.",
	},
	{
		Name: "oauth_applications", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
		// Never written, so an overwrite keeps a destination suspension; importRules re-applies a source one.
		ResetOnImport: []string{"suspended_at", "suspended_reason", "suspended_by"},
		// The app's webhook signing secret is sealed under the instance key, like each endpoint's copy.
		Secrets: []SecretColumn{
			{Column: "webhook_secret", Domain: KeyDomainInstance, PlaintextPrefix: "whsec_"},
		},
	},
	{
		Name: "oauth_access_grants", Group: models.OrgDataGroupCore,
		PartnerRefs:   []string{"application_id"},
		Scope:         scopeOrg + " AND application_id NOT IN ('" + models.GraphKitOAuthApplicationID.String() + "', '" + models.GraphKitMailboxApplicationID.String() + "', '" + models.GraphKitWorkspaceApplicationID.String() + "')",
		Owner:         scopeOrg,
		Note:          "GraphKit pins authorization to the issuing instance. Reconnect it on the destination.",
		ResetOnImport: []string{"last_used_at", "refresh_rotated_at", "refresh_replay_sealed"},
	},
	{
		// Below oauth_applications: an endpoint owned by an OAuth app carries
		// oauth_application_id, so the app has to exist first.
		Name: "webhook_endpoints", Group: models.OrgDataGroupCore,
		PartnerRefs:   []string{"oauth_application_id"},
		Scope:         scopeOrg + " AND oauth_grant_id IS NULL",
		Owner:         scopeOrg,
		Note:          "GraphKit registers a new callback when the destination is connected.",
		ResetOnImport: []string{"last_success_at", "last_failure_at", "last_failure_reason", "consecutive_failures", "first_failure_at", "auto_disabled_at", "disabled_reason"},
		// The signing secret is sealed under the instance key, so it has to be
		// re-sealed on the way across or the destination hands the receiver
		// signatures computed from ciphertext it could not read.
		Secrets: []SecretColumn{
			{Column: "secret", Domain: KeyDomainInstance, PlaintextPrefix: "whsec_"},
		},
	},
	{
		Name: "outreach_settings", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
	},
	{
		Name: "org_ai_settings", Group: models.OrgDataGroupCore,
		Scope: scopeOrgAlt,
		// Automatic reload charges a card on the source instance's Stripe
		// account, so it arrives off with no failure or notice history.
		ResetOnImport: []string{"auto_reload_enabled", "auto_topup_enabled", "auto_reload_failure_code", "auto_reload_failed_at",
			"low_balance_notified_at", "balance_out_notified_at"},
	},
	{
		Name: "advisor_settings", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
	},

	// ---------- contacts ----------
	{
		Name: "categories", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
		Note:  "The whole label registry travels, including ones no contact or conversation carries yet.",
	},
	{
		Name: "contacts", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
		// The destination re-derives location with its own resolver, on insert and on overwrite.
		ResetOnImport:           []string{"location_fingerprint"},
		ResetColumnsOnOverwrite: []string{"location_fingerprint"},
	},
	{
		Name: "contact_import_mappings", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
		Note:  "Column mappings the workspace confirmed for its contact imports, keyed by header set, so the same export maps itself on the destination too.",
	},
	{
		Name: "lead_searches", Group: models.OrgDataGroupContacts,
		Scope:         scopeOrg,
		ResetOnImport: []string{"next_cursor", "pages_fetched"},
		Note:          "Lead finder searches and saved searches. A provider's paging token only means something to the session that fetched it, so a search resumes from its first page.",
	},
	{
		Name: "leads", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
		Note:  "Businesses found with the lead finder, with what reading their websites found and the contact each became.",
	},
	{
		Name: "lead_search_hits", Group: models.OrgDataGroupContacts,
		Scope: `search_id IN (SELECT id FROM lead_searches WHERE organization_id = $1)`,
		Note:  "Which search found each lead, so a saved search reopens with its results.",
	},
	{
		Name: "lead_people", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
		Note:  "People found at each lead's business, with the address found or worked out for them and the contact each became.",
	},
	{
		Name: "linkedin_saved_searches", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
		Note:  "Named LinkedIn lead searches. A search runs on whichever LinkedIn account the destination connects.",
	},
	{
		Name: "contact_social_identities", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
		Note:  "Each contact's handle on LinkedIn, Instagram, WhatsApp, Telegram and Facebook, with the consent basis outreach there rests on.",
	},
	{
		Name: "contact_categories", Group: models.OrgDataGroupContacts,
		Scope: `contact_id IN ` + orgContacts,
	},
	{
		// What real mail showed about each address; the verdict on the
		// contact row is scored from it, so it travels with the contacts.
		Name: "contact_verification_evidence", Group: models.OrgDataGroupContacts,
		Scope: `contact_id IN ` + orgContacts,
	},
	{
		Name: "contact_notes", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
	},
	{
		Name: "segments", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
		Note:  "Conditions travel as written; ones naming a campaign or category still match once that group arrives.",
	},
	{
		Name: "segment_members", Group: models.OrgDataGroupContacts,
		Scope: `segment_id IN (SELECT id FROM segments WHERE organization_id = $1)`,
	},
	{
		Name: "crm_contact_records", Group: models.OrgDataGroupContacts,
		Scope:         scopeOrg,
		ResetOnImport: []string{"synced_at"},
		Note:          "A connected CRM's view of each contact (record id, owner, lifecycle stage, lead status, company).",
	},
	{
		Name: "contact_activities", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
	},
	{
		Name: "contact_research_runs", Group: models.OrgDataGroupContacts,
		Scope: scopeOrgAlt,
	},
	{
		// Core rather than events: the site key is what the customer's own
		// website already carries, so it has to survive the move or every
		// installed snippet goes dark.
		Name: "website_tracking_settings", Group: models.OrgDataGroupCore,
		Scope: scopeOrg,
		Note:  "The site key travels so snippets already installed keep reporting once the tracking host follows.",
	},
	{
		// After contacts: contact_id is nullable, so a contacts-less run
		// blanks it rather than aborting, and the visits arrive anonymous.
		Name: "website_visitors", Group: models.OrgDataGroupEvents,
		Scope: scopeOrg,
	},

	// ---------- campaigns ----------
	{
		Name: "folders", Group: models.OrgDataGroupCampaigns,
		Scope: scopeOrg,
		Note:  "The whole folder registry travels, including empty folders.",
	},
	{
		Name: "campaigns", Group: models.OrgDataGroupCampaigns,
		Scope: scopeOrg,
		// The tracking override is verified again on the destination.
		ResetOnImport: []string{"tracking_domain_verified", "tracking_domain_verified_at"},
	},
	{
		// A contacts-group table, but it sits here because campaign_id points at
		// campaigns and the import applies this list top to bottom. Selecting
		// contacts without campaigns is still fine: the reference is nullable,
		// so it is cleared rather than dangling.
		Name: "suppressed_recipients", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
		Note:  "Suppression must travel, or the destination re-mails people who already opted out.",
	},
	{
		Name: suppressionLiftsTable, Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
		Note:  "Address repairs respect removals made before the move.",
	},
	{
		Name: "campaign_folders", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
	},
	{
		// Below campaigns and folders, whose ids its scope arrays name; ids travel unchanged and are re-scoped on every read.
		Name: "client_reports", Group: models.OrgDataGroupCampaigns,
		Scope:         scopeOrg,
		ResetOnImport: []string{"token_hash", "token_hint", "link_created_at", "link_expires_at", "revoked_at"},
		Note:          "Reports travel with sharing off: a link names the source instance's host, so members mint a new one on the destination.",
	},
	{
		Name: "organization_member_campaign_access", Group: models.OrgDataGroupCampaigns,
		Scope: scopeOrg,
		Note:  "The campaign folders and campaigns a restricted member is granted. Left behind with the campaigns, a restricted member arrives with no campaign access.",
	},
	{
		// The forms tables live below campaigns despite belonging to the
		// Contacts group: each carries a campaign_id foreign key, and Tables is
		// applied top to bottom, so importing them earlier would hit a missing
		// campaign when both groups travel together.
		Name: "forms", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
		Note: "public_id travels so installed embed codes keep working after a move; " +
			"campaign_id is a nullable crossing the importer blanks when campaigns stay behind.",
		Blobs: []BlobColumn{
			{Column: "logo_url", Kind: BlobKindPublicURL},
			{Column: "cover_url", Kind: BlobKindPublicURL},
			{Column: "background_url", Kind: BlobKindPublicURL},
		},
	},
	{
		Name: "form_categories", Group: models.OrgDataGroupContacts,
		Scope: `form_id IN (SELECT id FROM forms WHERE organization_id = $1)`,
	},
	{
		Name: "form_segments", Group: models.OrgDataGroupContacts,
		Scope: `form_id IN (SELECT id FROM forms WHERE organization_id = $1)`,
	},
	{
		Name: "form_submissions", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
	},
	{
		Name: "form_links", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
		Note: "row ids are the tokens inside already-sent personalized URLs, so they travel verbatim; " +
			"campaign_id is a nullable crossing the importer blanks when campaigns stay behind.",
	},
	{
		// Kept in Contacts (not Events) because form_id is a NOT NULL crossing
		// into forms; the 180-day retention bounds the volume.
		Name: "form_events", Group: models.OrgDataGroupContacts,
		Scope: scopeOrg,
	},
	{
		Name: "sequences", Group: models.OrgDataGroupCampaigns,
		Scope: scopeOrg,
	},
	{
		Name: "campaign_attachments", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
		Blobs: []BlobColumn{{Column: "s3_key", Kind: BlobKindKey}},
	},
	{
		Name: "email_images", Group: models.OrgDataGroupCampaigns,
		Scope: scopeOrg,
		Note: "The workspace's image library for email bodies. Bytes travel, are restored public-read under the same key, and " +
			"the url is repointed at the destination; mail already sent keeps the address it was written with, so those images still load from the source.",
		Blobs: []BlobColumn{{Column: "storage_key", Kind: BlobKindKey}},
	},
	{
		Name: "campaign_senders", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
	},
	{
		Name: "campaign_email_tags", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
	},
	{
		Name: "campaign_advanced_settings", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
	},
	{
		Name: "campaign_ab_variants", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
	},
	{
		Name: "campaign_leads", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
	},
	{
		Name: "campaign_external_replies", Group: models.OrgDataGroupCampaigns,
		Scope: scopeOrg,
	},
	{
		// A campaign's scheduled placement test. Its run history names this
		// instance's tests, which import later in the list.
		Name: "placement_monitors", Group: models.OrgDataGroupCampaigns,
		Scope:         scopeOrg,
		ResetOnImport: []string{"last_test_id", "last_run_at", "last_alert_at", "last_error"},
	},
	{
		// The recipient's opt-out address. It travels because an unsubscribe
		// link a recipient already holds is a commitment for as long as it
		// says it is good for, and a moved instance answering it with
		// "invalid" breaks the one mechanism the email promised. Keyed on an
		// opaque token rather than on anything about this instance, so the
		// same address resolves on the other side. Signed links minted before
		// short tickets do not travel: they verify under the auth secret,
		// which is per instance.
		Name: "unsubscribe_links", Group: models.OrgDataGroupCampaigns,
		Scope: `organization_id = $1`,
	},
	{
		// Segments travel in the contacts group, which campaigns already
		// require, so both ends of the link exist by the time this applies.
		Name: "campaign_segments", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
	},
	{
		// Both contacts are in the contacts group, which campaigns require.
		Name: "campaign_lead_cc", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
		Note:  "Must travel with the leads, or a copied contact held on their own lead is released into a second sequence.",
	},
	{
		// Below campaign_leads and sequences, which it references.
		Name: "campaign_lead_step_overrides", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
		Note:  "Must travel, or a lead someone personalized an email for receives the step's shared copy instead.",
	},
	{
		Name: "campaign_lead_removals", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
		Note:  "Must travel, or linked segments on the destination re-add every lead the user removed by hand.",
	},
	{
		Name: "campaign_ab_assignments", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
	},
	{
		Name: "campaign_contact_progress", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
		// The send reservation names a task on the source instance. Carried
		// over, a step still in flight at export time would arrive looking
		// dispatched with no task and no worker result to ever resolve it, so
		// the lead would never be emailed. Cleared, an unsent step is simply
		// queued again; a sent one keeps its sent_at, which is what routing and
		// follow-up pacing actually read.
		ResetOnImport: []string{"dispatched_at", "dispatch_task_id"},
		Note:          "Carries per-contact step position, so a running campaign resumes instead of restarting from step one.",
	},
	{
		Name: "campaign_daily_sends", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
	},
	{
		Name: "preflight_reports", Group: models.OrgDataGroupCampaigns,
		Scope: scopeOrg,
	},

	// ---------- CRM ----------
	{
		Name: "pipelines", Group: models.OrgDataGroupCRM,
		Scope: scopeOrg,
	},
	{
		Name: "pipeline_stages", Group: models.OrgDataGroupCRM,
		Scope: `pipeline_id IN ` + orgPipelines,
	},
	{
		Name: "crm_task_types", Group: models.OrgDataGroupCRM,
		Scope: scopeOrg,
	},
	{
		Name: "deals", Group: models.OrgDataGroupCRM,
		Scope: scopeOrg,
	},
	{
		Name: "crm_tasks", Group: models.OrgDataGroupCRM,
		Scope: scopeOrg,
	},
	{
		Name: "meeting_bookings", Group: models.OrgDataGroupCRM,
		Scope: scopeOrg,
	},

	// ---------- automations and integrations ----------
	{
		Name: "integration_connections", Group: models.OrgDataGroupAutomations,
		Scope: scopeOrg,
		Secrets: []SecretColumn{
			{Column: "config_encrypted", Domain: KeyDomainOrgDEK},
			{Column: "access_token_encrypted", Domain: KeyDomainOrgDEK},
			{Column: "refresh_token_encrypted", Domain: KeyDomainOrgDEK},
			{Column: "inbound_secret_encrypted", Domain: KeyDomainOrgDEK, Plaintext: "inbound_secret", Digest: "inbound_secret_digest"},
		},
		ResetOnImport: []string{"last_synced_at", "last_error", "last_error_at", "health_checked_at"},
	},
	{
		Name: "crm_settings", Group: models.OrgDataGroupAutomations,
		Scope: scopeOrg,
		Note:  "Which CRM the workspace runs on and its setup choices. Twenty settings travel dormant until the same target identity is reverified on the destination.",
	},
	{
		Name: "twenty_target_bindings", Group: models.OrgDataGroupAutomations,
		Scope:            scopeOrg,
		ResetOnImport:    []string{"connection_id", "state", "updated_at"},
		ResetOnOverwrite: true,
		Note:             "The Twenty target identity travels as evidence, but the destination must reverify the connection before writes resume; the source connection UUID is instance-local.",
	},
	{
		Name: "twenty_field_bindings", Group: models.OrgDataGroupAutomations,
		Scope: scopeOrg,
		Note:  "Explicit Twenty schema mappings travel with the CRM settings and are revalidated against the destination workspace schema; provider UUIDs are never trusted without that revalidation.",
	},
	{
		Name: "twenty_field_baselines", Group: models.OrgDataGroupAutomations,
		Scope: scopeOrg,
		Note:  "Confirmed Twenty field values travel with their bindings so two-sided edits remain conflict-aware after an organization transfer.",
	},
	{
		Name: "twenty_relation_links", Group: models.OrgDataGroupAutomations,
		Scope: scopeOrg,
		Note:  "Durable Twenty task/note relation edge identities travel with their generation so relinks and archives stay accurate after transfer.",
	},
	{
		Name: "crm_owners", Group: models.OrgDataGroupAutomations,
		Scope: scopeOrg,
		Note:  "The connected CRM's users and the member each one was matched to.",
	},
	{
		Name: "crm_external_links", Group: models.OrgDataGroupAutomations,
		Scope: scopeOrg,
		Note:  "Which mirrored deal, task, note, pipeline or stage is which CRM record, so the destination updates the same records instead of creating duplicates.",
	},
	{
		Name: "automations", Group: models.OrgDataGroupAutomations,
		Scope: scopeOrg,
	},
	{
		Name: "integration_event_subscriptions", Group: models.OrgDataGroupAutomations,
		Scope: scopeOrg,
	},
	{
		Name: "integration_field_mappings", Group: models.OrgDataGroupAutomations,
		Scope: scopeOrg,
	},
	{
		Name: "integration_sync_runs", Group: models.OrgDataGroupAutomations,
		Scope: scopeOrg,
	},
	{
		Name: "automation_runs", Group: models.OrgDataGroupAutomations,
		Scope: scopeOrg,
	},
	{
		Name: "lead_sync_sources", Group: models.OrgDataGroupAutomations,
		Scope:         scopeOrg,
		ResetOnImport: []string{"last_synced_at", "last_result", "last_error"},
	},
	{
		Name: "salesforce_import_sources", Group: models.OrgDataGroupAutomations,
		Scope:         scopeOrg,
		ResetOnImport: []string{"status", "last_run_at", "last_result", "last_error"},
		Note:          "Saved Salesforce list view and Campaign imports. They point at the same org once the connection is reauthorized on the destination.",
	},
	{
		Name: "salesforce_import_members", Group: models.OrgDataGroupAutomations,
		Scope: `source_id IN (SELECT id FROM salesforce_import_sources WHERE organization_id = $1)`,
		Note:  "Which records each import already brought in, so a recurring import on the destination does not import them again.",
	},
	{
		Name: "apollo_import_sources", Group: models.OrgDataGroupAutomations,
		Scope:         scopeOrg,
		ResetOnImport: []string{"status", "last_run_at", "last_result", "last_error"},
		Note:          "Saved Apollo list imports. They read the same Apollo lists once the connection's key travels with it.",
	},
	{
		Name: "apollo_import_members", Group: models.OrgDataGroupAutomations,
		Scope: `source_id IN (SELECT id FROM apollo_import_sources WHERE organization_id = $1)`,
		Note:  "Which Apollo people each import already brought in, so a recurring import on the destination does not import them again.",
	},

	// ---------- assistant ----------
	{
		Name: "ai_skills", Group: models.OrgDataGroupAI,
		Scope: scopeOrgAlt,
	},
	{
		Name: "ai_mcp_servers", Group: models.OrgDataGroupAI,
		Scope: scopeOrgAlt,
		Secrets: []SecretColumn{
			{Column: "credentials_encrypted", Domain: KeyDomainOrgDEK},
		},
		ResetOnImport: []string{"last_error"},
	},
	{
		Name: "ai_tool_policies", Group: models.OrgDataGroupAI,
		Scope: scopeOrgAlt,
	},
	{
		Name: "agent_sessions", Group: models.OrgDataGroupAI,
		Scope: scopeOrgAlt,
	},
	{
		Name: "agent_messages", Group: models.OrgDataGroupAI,
		Scope: `session_id IN ` + orgSessions,
	},
	{
		Name: "ai_thread_drafts", Group: models.OrgDataGroupAI,
		Scope: scopeOrg, ResetOnImport: []string{"automatic_reply"},
	},
	{
		Name: "compose_drafts", Group: models.OrgDataGroupAI,
		Scope: scopeOrg,
	},
	{
		Name: "reply_templates", Group: models.OrgDataGroupAI,
		Scope: scopeOrg,
	},

	// ---------- warmup ----------
	{
		Name: "warmup_routing_rules", Group: models.OrgDataGroupWarmup,
		Scope: scopeOrg,
	},
	{
		Name: "warmup_statistics", Group: models.OrgDataGroupWarmup,
		Scope: `email_account_id IN ` + orgMailboxes,
		Note:  "Warmup volume history travels so the destination resumes the ramp instead of restarting at the floor.",
	},
	{
		Name: "warmup_placement_daily", Group: models.OrgDataGroupWarmup,
		Scope: `sender_account_id IN ` + orgMailboxes,
		Note:  "Where each mailbox's warmup mail landed, day by day, so its deliverability history arrives with it.",
	},
	{
		Name: "warmup_appeals", Group: models.OrgDataGroupWarmup,
		Scope: `email_account_id IN ` + orgMailboxes,
	},
	{
		Name: "warmup_spam_reports", Group: models.OrgDataGroupWarmup,
		PartnerRefs: []string{"reported_account_id"},
		Scope:       `reporter_account_id IN ` + orgMailboxes,
	},
	{
		Name: "warmup_pool_participants", Group: models.OrgDataGroupWarmup,
		Scope:      `email_account_id IN ` + orgMailboxes,
		ImportSkip: true,
		Note:       "Pool rows are instance-global, so membership is re-earned on the destination rather than asserted by an archive.",
	},
	{
		Name: "warmup_reputation_ledger", Group: models.OrgDataGroupWarmup,
		Scope: `organization_id = $1`,
		Note:  "The standing of every penalised address, current or removed, kept by a trigger on the pool rows so adding a mailbox back is not a reset. It travels: a block is about the mailbox's conduct rather than this instance, and since pool rows do not, this is how a blocked mailbox arrives blocked.",
	},
	{
		Name: "warmup_admin_actions", Group: models.OrgDataGroupWarmup,
		Scope:      `email_account_id IN ` + orgMailboxes,
		ImportSkip: true,
		Note:       "Records what a platform admin on the source instance did; meaningless as an assertion about the destination.",
	},

	// ---------- inbox ----------
	{
		Name: "unibox_mailboxes", Group: models.OrgDataGroupInbox,
		Scope: `email_id IN ` + orgMailboxes,
	},
	{
		Name: "unibox_emails", Group: models.OrgDataGroupInbox,
		Scope:         `email_id IN ` + orgMailboxes,
		ResetOnImport: []string{"campaign_reply_claimed_at", "campaign_reply_claim_token", "campaign_reply_processed_at"},
	},
	{
		Name: mailboxBodiesTable, Group: models.OrgDataGroupInbox,
		Scope: scopeOrg + ` AND unfiled_since IS NULL AND email_id IN ` + orgMailboxes + `
			AND EXISTS (SELECT 1 FROM unibox_emails u WHERE u.email_id=mailbox_message_bodies.email_id AND u.id=mailbox_message_bodies.id)
			AND NOT EXISTS (SELECT 1 FROM unibox_pending_emails p WHERE p.email_account_id=mailbox_message_bodies.email_id AND p.id=mailbox_message_bodies.id)
			AND NOT EXISTS (SELECT 1 FROM sync_arrival_outbox o WHERE o.email_id=mailbox_message_bodies.email_id AND o.id=mailbox_message_bodies.id AND o.stage=0)`,
		Owner:           scopeOrg + ` AND email_id IN ` + orgMailboxes,
		Secrets:         []SecretColumn{{Column: "payload", Domain: KeyDomainOrgDEK}},
		ExcludeOnExport: []string{"sent_digest", "unfiled_since"},
		ResetOnImport:   []string{"sent_digest", "unfiled_since"},
		Note:            "Only visible mailbox copies travel, sealed for the archive. Warmup and pending deliveries stay local.",
	},
	{
		Name: "unibox_thread_labels", Group: models.OrgDataGroupInbox,
		Scope: scopeOrg,
	},
	{
		Name: "unibox_snoozes", Group: models.OrgDataGroupInbox,
		Scope: scopeOrg,
	},
	{
		Name: "inbox_tag_results", Group: models.OrgDataGroupInbox,
		Scope: scopeOrg + ` AND status = 'complete'`,
		Owner: scopeOrg,
		Note: "Automatic tagging verdicts, including the raw probabilities. They travel because retuning the weights " +
			"against stored answers is free while re-running the model over the history is not. Below email_accounts, " +
			"which it references.",
	},
	{
		Name: "email_message_map", Group: models.OrgDataGroupInbox,
		Scope: `email_id IN ` + orgMailboxes + ` AND NOT EXISTS (SELECT 1 FROM sync_arrival_outbox o WHERE o.user_id=email_message_map.user_id AND o.email_id=email_message_map.email_id AND o.message_id=email_message_map.message_id AND o.stage=0)`,
		Owner: `email_id IN ` + orgMailboxes,
		Note:  "Maps provider message ids to internal ones, so replies still thread after the move.",
	},
	{
		Name: "email_history_ids", Group: models.OrgDataGroupInbox,
		Scope:      `email_id IN ` + orgMailboxes,
		ImportSkip: true,
		Note:       "A sync checkpoint from the source. Replaying it would make the destination skip everything that arrived between export and import, so it re-syncs from scratch instead.",
	},
	{
		Name: "email_delta_links", Group: models.OrgDataGroupInbox,
		Scope:      `email_id IN ` + orgMailboxes,
		ImportSkip: true,
		Note:       "Same reason as email_history_ids.",
	},

	// ---------- send pipeline ----------
	{
		Name: "tasks", Group: models.OrgDataGroupSending,
		ExcludeJSONOnExport: []JSONColumnExclusion{{Column: "send_executor_result", Keys: []string{"transport_generation"}}},
		// A placement probe's task stays behind: a pending one would send from
		// the destination to the source instance's seeds.
		Scope: `email_account_id IN ` + orgMailboxes + ` AND task_type <> 'placement'`,
		Owner: `email_account_id IN ` + orgMailboxes,
		// The handle belongs to the source instance's queue.
		ResetOnImport: []string{"cloud_task_name", "send_executor_nonce", "send_executor_worker", "send_executor_started_at", "send_executor_result", "dispatch_retry_at", "dispatch_failure_since", "dispatch_failure_at", "dispatch_claimed_until"},
	},
	{
		Name: "outbound_attempts", Group: models.OrgDataGroupSending,
		Scope: `email_account_id IN (SELECT id FROM email_accounts WHERE organization_id = $1)`,
	},
	{
		Name: "send_recovery_resolutions", Group: models.OrgDataGroupSending,
		ExcludeJSONOnExport: []JSONColumnExclusion{{Column: "confirmed_result", Keys: []string{"transport_generation"}}},
		Scope:               scopeOrg,
		Owner:               scopeOrg,
		ResetOnImport:       []string{"recorded_locally_at", "conflict_resolved_at"},
		ResetOnOverwrite:    true,
		Note:                "Recovery evidence travels as history. Source-instance results and resolutions cannot execute or release a conflict hold after import; fresh local confirmation or independent authoritative worker evidence is required.",
	},
	{
		// An AI-group table, but it sits here because task_id points at tasks.
		// Selecting AI without the send pipeline is still fine: the reference is
		// nullable, so it is cleared rather than dangling.
		Name: "reply_intents", Group: models.OrgDataGroupAI,
		Scope: scopeOrg,
	},
	{
		Name: "email_tasks", Group: models.OrgDataGroupSending,
		Scope: `task_id IN ` + orgTasks,
		Secrets: []SecretColumn{
			{Column: "subject", Domain: KeyDomainOrgDEK, Guard: "encrypted"},
			{Column: "body", Domain: KeyDomainOrgDEK, Guard: "encrypted"},
			{Column: "body_html", Domain: KeyDomainOrgDEK, Guard: "encrypted"},
			{Column: "body_plain", Domain: KeyDomainOrgDEK, Guard: "encrypted"},
			{Column: "forwarded_html", Domain: KeyDomainOrgDEK, Guard: "encrypted"},
			{Column: "forwarded_plain", Domain: KeyDomainOrgDEK, Guard: "encrypted"},
			{Column: "quoted_html", Domain: KeyDomainOrgDEK, Guard: "encrypted"},
			{Column: "quoted_plain", Domain: KeyDomainOrgDEK, Guard: "encrypted"},
		},
	},
	{
		Name: "campaign_tasks", Group: models.OrgDataGroupSending,
		Scope:         `task_id IN ` + orgTasks,
		ResetOnImport: []string{"dispatch_intent"},
	},
	{
		Name: "warmup_tasks", Group: models.OrgDataGroupSending,
		ExcludeJSONOnExport: []JSONColumnExclusion{{Column: "dispatch_result", Keys: []string{"transport_generation"}}},
		PartnerRefs:         []string{"target_account_id"},
		Scope:               `task_id IN ` + orgTasks,
		ResetOnImport:       []string{"parent_task_id", "parent_received_id", "parent_message_id", "lineage_version", "schedule_revision", "queued_revision", "dispatch_nonce", "dispatch_worker_id", "dispatch_started_at", "dispatch_result", "warmup_charged_date", "warmup_reply_charged", "warmup_refunded_at"},
	},
	{
		Name: "warmup_tokens", Group: models.OrgDataGroupSending,
		PartnerRefs: []string{"recipient_account_id"},
		Scope:       `task_id IN ` + orgTasks,
	},
	{
		Name: "warmup_recovery_identifiers", Group: models.OrgDataGroupWarmup,
		Scope: scopeOrg,
	},
	{
		Name: "task_failures", Group: models.OrgDataGroupSending,
		Scope: `task_id IN ` + orgTasks,
	},
	{
		Name: "task_dead_letters", Group: models.OrgDataGroupSending,
		Scope: `task_id IN ` + orgTasks,
	},
	{
		Name: "task_execution_keys", Group: models.OrgDataGroupSending,
		Scope: `task_id IN ` + orgTasks,
	},
	{
		Name: "daily_email_counts", Group: models.OrgDataGroupSending,
		Scope: `email_account_id IN ` + orgMailboxes,
		Note:  "Today's counter travels, so a mailbox cannot double its daily volume by being migrated mid-day.",
	},
	{
		Name: "email_account_daily_plan", Group: models.OrgDataGroupSending,
		Scope: `email_account_id IN ` + orgMailboxes,
	},
	{
		Name: "email_account_errors", Group: models.OrgDataGroupSending,
		Scope:            `email_account_id IN ` + orgMailboxes,
		ResetOnImport:    []string{"operation", "observation_source", "received_at"},
		ResetOnOverwrite: true,
		Note:             "Historical reports travel; operation and clock provenance reset to unknown on the destination.",
	},
	{
		// A direct send mints its tickets with a nil campaign id, so the owning task scopes them too.
		Name: "tracked_links", Group: models.OrgDataGroupSending,
		Scope: `(campaign_id IN ` + orgCampaigns + ` OR task_id IN ` + orgTasks + `)`,
		Owner: `(campaign_id IN ` + orgCampaigns + ` OR task_id IN (SELECT id FROM tasks WHERE email_account_id IN ` + orgMailboxes + `))`,
		Note:  "Click tickets from campaign and direct sends already in the wild keep resolving after the move, provided the tracking domain follows.",
	},
	{
		// Campaign engagement like campaign_contact_progress, one row per
		// link. Sits below tracked_links because of the nullable ticket
		// reference, which the importer blanks when send history stays behind.
		Name: "email_link_clicks", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
	},
	{
		// The per-event open log beside the click log: same keys, same
		// scope, no ticket reference. task_id is an opaque id from the source
		// instance, used only to group a step's opens.
		Name: "email_opens", Group: models.OrgDataGroupCampaigns,
		Scope: `campaign_id IN ` + orgCampaigns,
	},

	// ---------- delivery events ----------
	{
		Name: "deliverability_events", Group: models.OrgDataGroupEvents,
		Scope: scopeOrg,
	},
	{
		// A batch travels as a record of its senders and results. It lands
		// inactive, so the destination never resumes sending it.
		Name: "placement_batches", Group: models.OrgDataGroupEvents,
		Scope:         scopeOrg,
		ResetOnImport: []string{"active", "lease_until", "last_tick_at"},
	},
	{
		Name: "placement_batch_senders", Group: models.OrgDataGroupEvents,
		Scope: `batch_id IN (SELECT id FROM placement_batches WHERE organization_id = $1)`,
	},
	{
		// The results travel as a record. The link to a cloud-run test and the
		// seeds on the source instance's panel do not, and neither does a
		// credit charge, whose ledger stays behind.
		Name: "placement_tests", Group: models.OrgDataGroupEvents,
		Scope:         scopeOrg,
		ResetOnImport: []string{"remote_instance_id", "remote_test_id", "credits_charged", "credits_refunded", "credits_settled_at"},
	},
	{
		Name: "placement_results", Group: models.OrgDataGroupEvents,
		PartnerRefs: []string{"seed_account_id"},
		Scope: `test_id IN (SELECT pt.id FROM placement_tests pt WHERE pt.organization_id=$1 AND
			(pt.panel<>'managed' OR (pt.status='completed' AND NOT EXISTS (
				SELECT 1 FROM placement_results pr WHERE pr.test_id=pt.id AND pr.folder IN ('pending','cancelled','failed')))))`,
		Owner:         `test_id IN ` + orgPlacements,
		ResetOnImport: []string{"seed_account_id", "remote_seed_id", "task_id", "remote_synced_at"},
	},
	{
		Name: "webhook_deliveries", Group: models.OrgDataGroupEvents,
		Scope:       scopeOrg + " AND endpoint_id IN (SELECT id FROM webhook_endpoints WHERE organization_id = $1 AND oauth_grant_id IS NULL)",
		Owner:       scopeOrg,
		SkipWithout: []string{"endpoint_id"},
		Note:        "Delivery history travels only with its endpoint.",
	},
	{
		Name: "webhook_event_drops", Group: models.OrgDataGroupEvents,
		Scope: scopeOrg,
	},
	{
		Name: "api_key_usage_logs", Group: models.OrgDataGroupEvents,
		Scope: `api_key_id IN ` + orgAPIKeys,
	},
	{
		// Bounded by the workspace's own retention window, so even a busy
		// site adds at most a year of rows; the events group is already the
		// opt-out for volume.
		Name: "website_page_hits", Group: models.OrgDataGroupEvents,
		Scope: scopeOrg,
		Note:  "Page views collected under the workspace's consent setting. The retention sweep on the destination keeps pruning them by the imported window.",
	},

	// ---------- logs ----------
	{
		Name: "audit_logs", Group: models.OrgDataGroupLogs,
		Scope: scopeOrg,
	},
	{
		Name: "campaign_logs", Group: models.OrgDataGroupLogs,
		Scope: `campaign_id IN ` + orgCampaigns,
	},
	{
		Name: "notifications", Group: models.OrgDataGroupLogs,
		Scope:         scopeOrg,
		ResetOnImport: []string{"email_state", "email_due_at", "email_attempts"},
		Note:          "Pending digest state is cleared so an import cannot re-send a month of notification emails.",
	},
	{
		Name: "advisor_runs", Group: models.OrgDataGroupLogs,
		Scope: scopeOrg,
	},
	{
		Name: "advisor_findings", Group: models.OrgDataGroupLogs,
		Scope: scopeOrg,
	},
	{
		Name: "advisor_feedback", Group: models.OrgDataGroupLogs,
		Scope: scopeOrg,
	},
	{
		Name: "advisor_narrations", Group: models.OrgDataGroupLogs,
		Scope: scopeOrg,
	},

	// ---------- billing: exported for the record, never applied ----------
	{
		Name: "subscriptions", Group: models.OrgDataGroupBilling,
		Scope: scopeOrg, ImportSkip: true,
		Note: "Stripe identifiers belong to the source instance's Stripe account; the destination issues its own subscription.",
	},
	{
		Name: "credit_ledger", Group: models.OrgDataGroupBilling,
		Scope: scopeOrgAlt, ImportSkip: true,
		Note: "Importing a balance would mint credits the destination was never paid for.",
	},
	{
		Name: "credit_ledger_transactions", Group: models.OrgDataGroupBilling,
		Scope: scopeOrgAlt, ImportSkip: true,
	},
	{
		Name: "credit_auto_topup_attempts", Group: models.OrgDataGroupBilling,
		Scope: scopeOrg, ImportSkip: true,
		Note: "Stripe charge attempts belong to the source instance's Stripe account.",
	},
	{
		Name: "referral_earnings_ledger", Group: models.OrgDataGroupBilling,
		Scope: scopeOrgAlt, ImportSkip: true,
	},
	{
		Name: "referral_earnings_transactions", Group: models.OrgDataGroupBilling,
		Scope: scopeOrgAlt, ImportSkip: true,
	},
	{
		Name: "discount_redemptions", Group: models.OrgDataGroupBilling,
		Scope: scopeOrg, ImportSkip: true,
	},
	{
		Name: "organization_limit_overrides", Group: models.OrgDataGroupBilling,
		Scope: scopeOrg, ImportSkip: true,
		Note: "A plan override is a grant by one platform's operators, not a property the workspace carries with it.",
	},
	{
		Name: "limit_increase_requests", Group: models.OrgDataGroupBilling,
		Scope: scopeOrg, ImportSkip: true,
	},
}

// ExcludedTables are org-owned relations an archive deliberately never carries,
// with the reason. Kept as data so the docs page and the coverage test both
// read from one list instead of restating it.
var ExcludedTables = map[string]string{
	"agent_autonomy":                   "Agent grants bind to credentials on this instance.",
	"agent_operations":                 "Operation keys and budget reservations are instance-local.",
	"unibox_archive_queue":             "Pending archive events and actions drain on the source instance. Workspace imports must never replay them.",
	"unibox_thread_updates":            "Pending reply label cleanup and draft refreshes run on the source instance before export.",
	"graphkit_workspace_connections":   "Workspace access and synchronization belong to this issuer. Reconnect GraphKit on the destination.",
	"outbound_message_bodies":          "Encrypted executor payloads belong to a live reservation on the source worker. Only full-instance backups retain them.",
	"store_accounts":                   "Bought through this instance's GraphKit partner account and billed from this instance's ledger; the purchase cannot move with an archive. The connected mailboxes travel, and a domain leaves through transfer-out.",
	"store_quotes":                     "Bought through this instance's GraphKit partner account and billed from this instance's ledger; the purchase cannot move with an archive. The connected mailboxes travel, and a domain leaves through transfer-out.",
	"store_graphkit_connection":        "The instance's own GraphKit connection, not workspace data; its secrets are sealed under this instance's key.",
	"store_graphkit_connect_attempts":  "One-click GraphKit connects an instance admin started on this instance, not workspace data; the verifier is sealed under this instance's key.",
	"store_orders":                     "Bought through this instance's GraphKit partner account and billed from this instance's ledger; the purchase cannot move with an archive. The connected mailboxes travel, and a domain leaves through transfer-out.",
	"store_domains":                    "Bought through this instance's GraphKit partner account and billed from this instance's ledger; the purchase cannot move with an archive. The connected mailboxes travel, and a domain leaves through transfer-out.",
	"store_mailboxes":                  "Bought through this instance's GraphKit partner account and billed from this instance's ledger; the purchase cannot move with an archive. The connected mailboxes travel, and a domain leaves through transfer-out.",
	"store_photos":                     "Photos uploaded for mailboxes bought through this instance's GraphKit partner account. They are already set as each mailbox's profile picture at its provider, and the connected mailboxes carry their own photo when they travel.",
	"store_webhook_events":             "Which GraphKit webhook deliveries this instance already applied. Instance-local dedupe.",
	"store_signin_links":               "Single-use sign-in links minted for mailboxes bought through this instance's GraphKit partner account; they name this instance and its purchases.",
	"social_workspaces":                "The workspace's social mode at this instance's GraphKit partner account. The destination links or connects again through its own.",
	"social_accounts":                  "Social accounts connected through this instance's GraphKit partner account and billed from this instance's ledger. A session cannot move with an archive; the destination connects the accounts again.",
	"social_connect_sessions":          "Connect sessions at this instance's GraphKit partner account and the first-month charges they took on this instance's ledger.",
	"social_conversations":             "Conversations synced from social accounts connected through this instance's GraphKit partner account; they sync again when the destination connects the accounts.",
	"social_messages":                  "Messages synced from social accounts connected through this instance's GraphKit partner account; they sync again when the destination connects the accounts.",
	"campaign_social_accounts":         "Which social accounts run a campaign's social steps. The accounts do not travel, so the destination picks them again after connecting its own.",
	"social_actions":                   "Social actions queued at this instance's GraphKit partner account for campaign steps; the action ids mean nothing at another instance.",
	"social_contact_state":             "Invitation, connection, reply and Open Profile state between campaign contacts and social accounts connected through this instance's GraphKit partner account; it rebuilds when the destination connects the accounts.",
	"linkedin_imports":                 "Progress of background LinkedIn imports on this instance. The contacts they created travel with the contacts group.",
	"organization_partner_referrals":   "Legacy partner attribution stays with the original instance.",
	"organization_dub_clicks":          "Legacy click review belongs to the source instance's Dub program.",
	"organization_tolt_referrals":      "The Tolt customer belongs to this instance's partner program.",
	"organization_tolt_payments":       "Partner commissions stay with the original Stripe invoices.",
	"partner_organizations":            "The link to the reseller that manages and bills the workspace names a partner, its keys and its billing on the source instance. An imported workspace is an ordinary one; the reseller links a workspace again through its own API.",
	"partner_mailboxes":                "Which mailboxes a reseller attached, what it enabled each for and the days it is billed for name a partner and its billing on the source instance. The mailboxes themselves travel; an imported workspace is unmanaged, so nothing holds them.",
	"partner_connect_links":            "A reseller's single-use connect links name the partner and return to its hosts on the source instance, and open ones are live capabilities. The mailboxes they connected travel.",
	"mailbox_connect_links":            "Single-use sign-in links whose URL points at the source instance and whose secret only the recipient holds. The mailboxes they connected travel; open links do not, so new ones are created on the destination.",
	"agency_clients":                   "The link to an agency, its billing and its shared send pool belongs to the source instance. An imported workspace starts outside any agency; the agency attaches it again on the destination.",
	"agency_vendor_connections":        "Inbox vendor accounts an agency holds for its clients, kept against the agency and sealed with the instance key. A client workspace's own connection to one travels without the agency's key.",
	"agency_ai_transactions":           "The agency's ledger of its shared AI balance on the source instance, kept against the agency rather than the workspace. Money already moved into the workspace travels in its own balance; the destination's agency funds it from when it attaches it.",
	"agency_pool_usage_days":           "The agency's ledger of pool use on the source instance, kept against the agency rather than the workspace. The destination's agency counts the workspace's sends from when it attaches it.",
	"website_domains":                  "A website's proof is a TXT value bound to the source workspace, so it proves nothing for the destination. The destination shows its own TXT value on each sending-domain redirect that points at the website, and serves redirects and forms there once it is published.",
	"warmup_conversation_mailboxes":    "Instance-local content reuse reservations against the shared warmup conversation library. Destination mailboxes build their own content history; full instance backups retain these reservations.",
	"email_account_transport_recovery": "Source-instance sync and provider-confirmed-send recovery clocks cannot authorize destination recovery. Full instance database backups retain them.",
	"mailbox_grant_recovery":           "Refreshed mailbox tokens waiting, sealed under this instance's keys, to be written to the mailbox. The mailbox's stored credentials are what travels; full instance backups retain the queue.",
	"mailbox_push_channels":            "A Gmail watch or Graph subscription is registered by this instance's workers for this instance's notification endpoint. The destination opens its own channels once its workers load the mailboxes.",
	"mailbox_body_backfill":            "Pending copies from this instance's blob provider. The destination discovers its own local originals.",
	"sync_arrival_outbox":              "Encrypted, org-key-owned arrival delivery queue bound to this instance's provider handles and body storage. Pending maps are excluded too so destination sync retries them; no queue secrets or blob references travel. Full instance backups retain queue, org keys and bodies together.",
	"send_result_effects":              "Source-instance reconciliation delivery queue. Pending webhook and notification effects must drain on the source; imports must not replay customer notifications. Full instance backups retain the durable outbox.",
	"managed_placement_assignments":    "Private network routing and receiving limits belong to this instance. A placement history grants no permission to contact another workspace.",
	"warmup_received":                  "Raw receiving-mailbox observations and provider thread handles are source-instance evidence, not portable send authority. Aggregated warmup placement history travels; imported threads cannot continue without new verified observations.",
	"diagnostic_auth_verifications":    "Bounded DKIM observations and grants bind source-instance workers, provider messages and cross-workspace diagnostic parents. They cannot authorize imported mail; destination verification starts unknown. Full instance database backups retain them.",
	"warmup_pending_filings":           "Provider filing awaiting acknowledgement on this instance. The destination resyncs mailbox messages.",
	"unibox_pending_emails":            "Unverified mailbox-sync events awaiting this instance's warmup checks. The destination resyncs provider mail with its own warmup and cloud-link state.",
	"organization_encrypted_keys":      "The organization's data key, wrapped by the source instance's KMS. The destination cannot unwrap it, and shipping it would put every org secret behind one exported blob.",
	"api_idempotency_keys":             "A short-lived replay cache for in-flight API requests.",
	"realtime_events":                  "The websocket outbox. Every row is already delivered or expired.",
	"integration_oauth_states":         "In-flight OAuth handshakes, valid for minutes and bound to the source instance's redirect URL.",
	"crm_sync_jobs":                    "The outbox of pending CRM writes on this instance; the destination's own events feed its outbox.",
	"crm_sync_cursors":                 "Pull checkpoints for this instance; the destination starts its own pull.",
	"twenty_operation_ledger":          "Ambiguous Twenty mutations are instance-local and must be resolved on the source before a workspace moves.",
	"twenty_pull_checkpoints":          "Twenty pull leases and cursors are instance-local; the destination starts a fresh verified pull.",
	"twenty_cutover_runs":              "Transient Twenty cutover preview runs are instance-local and never move in an organization archive.",
	"twenty_cutover_stage_rows":        "Transient Twenty cutover staging rows are instance-local and never move in an organization archive.",
	"apollo_enrichment_runs":           "The progress of enrichment requests run on this instance. What they found is already on the contacts, which travel.",
	"lead_enrichment_runs":             "The progress of website reads run on this instance. What they found is already on the leads, which travel.",
	"salesforce_record_links":          "Which Salesforce record each contact is, with a cached copy of it. The destination links contacts again by address the first time it syncs or shows them, and reads the record fresh.",
	"salesforce_activity_queue":        "Activity waiting to be logged in Salesforce, and the recent outcome of what was. What was logged is already in Salesforce; what was waiting belongs to this instance's drain.",
	"salesforce_sync_state":            "Where this instance's pull loop got to in each Salesforce org, and the API calls it counted today. The destination starts its own cursor when the connection first syncs.",
	"oauth_authorization_codes":        "Single-use authorization codes, valid for seconds.",
	"oauth_developer_blocks":           "An operator's decision on the source instance about who may build apps there; the destination's operators decide for theirs.",
	"app_directory_listings":           "A publication on the source instance's community directory, featured or hidden by its team. Publish again on the destination, where its own team decides.",
	"scheduled_deletions":              "Instance lifecycle state. Importing a pending deletion would schedule the destination workspace for destruction.",
	"dedicated_worker_assignments":     "Worker topology, which is a property of the instance rather than the workspace.",
	"warmup_spam_moves":                "Per-message attribution evidence for warmup mail this instance synced, kept only to decide recent tampering; the destination judges its own.",
	"mailbox_owner_activity":           "Five-minute buckets of sync-observed owner activity on this instance, read only to attribute recent spam moves.",
	"warmup_pools":                     "Instance-global pool definitions shared by every workspace on the instance.",
	"pool_link_codes":                  "In-flight link handshakes between a self-hosted instance and this cloud, valid for minutes.",
	"cli_auth_codes":                   "In-flight `warmbly auth login` handshakes, valid for minutes. The API key an approval mints does travel, with the api_keys rows.",
	"pool_link_instances":              "Self-hosted instances linked to this workspace's pool allowance. The token hash only authenticates against this instance, and the enrolled mailboxes are mirrors of mailboxes that live elsewhere.",
	"pool_link_mailboxes":              "Which mailbox rows are warmup-only mirrors for a linked instance. They follow pool_link_instances, which does not travel.",
	"organization_plan_offers":         "A private plan this instance's operators let the workspace buy. It names a plan and a price on the source instance; the destination's operators decide their own offers.",
	"pool_link_self_execution_grants":  "Retired operator grants from when linked instances could warm without handing over credentials. Nothing reads them, and they belong to this instance.",
	"pool_link_commands":               "Retired warmup commands once queued for a linked instance, sealed with the workspace key and bound to its link, which does not travel.",
	"pool_link_arrivals":               "Retired handles a linked instance gave for warmup mail it reported, bound to provider coordinates on that instance and to its link, which does not travel.",
	"pool_link_reporter_trust":         "Retired placement-report audits of mailboxes a linked instance ran. They describe this instance's link, which does not travel.",
	"cloud_link":                       "Workspace connections to Warmbly Cloud and legacy instance links: their encrypted tokens only work on this installation and do not travel.",
	"cloud_link_mailboxes":             "Which local mailboxes Warmbly Cloud warms for this instance. The enrollment belongs to the link, which does not travel.",
	"cloud_link_commands":              "Retired warmup commands Warmbly Cloud once leased to this instance, sealed with the workspace key and bound to its link, which does not travel.",
	"cloud_link_reports":               "Retired command results and observations once owed to Warmbly Cloud over this instance's link, which does not travel.",
	"cloud_link_warmup_messages":       "Retired handles this instance gave Warmbly Cloud for warmup mail, bound to its link and to provider coordinates on this instance.",
	"warmup_conversations":             "The instance's shared warmup content library, not workspace data.",
	"copy_judgments":                   "A cache of copy judgments keyed by the hash of the words judged, no longer written; nothing reads it.",
	"warmup_thread_messages":           "Message identifiers this instance recognised as turns of a warmup conversation, so the reply to each is recognised too. The destination syncs provider mail afresh and rebuilds it from the warmup tokens, which do travel.",
	"sessions":                         "Live login sessions. They are bound to the source instance's signing key and must not survive a move.",
	"mailbox_erasures":                 "Erasure still owed for a mailbox this instance deleted: a grant to revoke at the provider, and message bodies to remove from this instance's blob store. Both name work on the instance that wrote the row, and the mailboxes are already gone.",
	"login_history":                    "Where people signed in from, kept only to compare a new sign-in against recent ones. It belongs to the person rather than the workspace, and a destination must build its own baseline before it can call anything anomalous.",
	"mailbox_imports":                  "Mailbox imports in progress or recently finished. They are work this instance is doing, and their rows hold credentials in flight, which live on only as the mailboxes they created.",
	"mailbox_import_rows":              "The rows of a mailbox import, with credentials sealed until each row is connected. They follow mailbox_imports, which does not travel.",
	"contact_imports":                  "Contact imports in progress or recently finished. They are work this instance is doing; the contacts they created travel with the contacts group.",
	"contact_import_rows":              "The uploaded rows of a contact import and what became of each. They follow contact_imports, which does not travel.",
	"tool_migrations":                  "Migrations from another outreach tool. They are work this instance is doing and hold the other tool's keys while they run; what they brought over travels in its own tables.",
	"tool_migration_targets":           "The workspaces a migration from another tool writes into and its progress in each. They follow tool_migrations, which does not travel.",
	"tool_migration_items":             "Which campaigns and contacts a migration from another tool already created, so a resumed run does not create them twice. They follow tool_migrations, which does not travel.",
	"placement_renders":                "The copy a tracking comparison is sending to each seed, sealed so both halves send the same words. It lives only while the comparison runs, and a copy that had not been sent stays behind with its task.",
	"inbox_follow_up_sweeps":           "This instance's hourly follow-up sweep state for the workspace: where its cycle stopped (by this instance's mailbox and message row ids), how far it has checked changed conversations, and which walker holds it. The destination starts its own cycle at the newest conversation.",
	"slack_user_links":                 "Which Slack member speaks for which Warmbly member. Slack delivers that member's messages to the instance whose Slack app the workspace installed, so each member links again after the workspace reconnects Slack on the destination.",
	"slack_link_codes":                 "In-flight Slack account links, valid for minutes.",
	"slack_agent_threads":              "Which Slack thread the assistant answers in for which conversation. The Slack install they belong to does not travel; the conversations themselves do, with agent_sessions.",
	"slack_inbox_threads":              "Which Slack thread mirrors which inbox conversation. The Slack install and its channel do not travel; the conversations themselves do, with the unified inbox.",
	"user_view_preferences":            "Personal list layouts, unibox rail arrangements and mailbox import preferences belong to each member and reset on the destination.",
	"campaign_send_plan_snapshots":     "Today's precomputed send plan for a campaign, derived from the campaign, its leads, its mailboxes and this instance's limits, which all travel. Keyed to this instance's budget day, and naming mailboxes and workers. The destination's own background snapshotter recomputes it.",
	"org_export_jobs":                  "The exports this instance ran for the workspace, each naming an archive in this instance's object storage that expires after 7 days. The archive is the export; the destination keeps its own list.",
	"org_import_jobs":                  "The imports this instance ran into the workspace, with their progress and the uploaded archive's storage key here. An import is work the instance doing it records for itself.",
	"client_connect_links":             "Client connect links are live capabilities: the stored hash still opens the link wherever it is loaded, and the URL names this instance's forms host. Moving one would hand a working way into the destination workspace to whoever holds a link sent for the source. The mailboxes they connected travel; members send new links from the destination.",
	"client_report_schedules":          "A schedule emails people outside the workspace. While a workspace exists on both instances during a move, carrying it would send the client every report twice, so members set it again on the destination.",
	"client_report_deliveries":         "The send log of scheduled report emails and the link each one carried, which opens a page on the source instance's host.",
	"client_connect_link_uses":         "Which mailboxes each client connect link connected. They follow client_connect_links, which does not travel; the mailboxes themselves do.",
}

// TableByName indexes the transfer registry.
var TableByName = func() map[string]*Table {
	m := make(map[string]*Table, len(Tables))
	for i := range Tables {
		m[Tables[i].Name] = &Tables[i]
	}
	return m
}()

// GroupTables returns the tables belonging to the selected groups, in
// dependency order. An empty selection means every group.
func GroupTables(groups []models.OrgDataGroup) []*Table {
	want := make(map[models.OrgDataGroup]bool, len(groups))
	for _, g := range groups {
		want[g] = true
	}
	out := make([]*Table, 0, len(Tables))
	for i := range Tables {
		t := &Tables[i]
		if len(want) == 0 || want[t.Group] || t.Group == models.OrgDataGroupCore {
			out = append(out, t)
		}
	}
	return out
}

func mailboxCredentialInvalidations() []repository.ImportInvalidation {
	return []repository.ImportInvalidation{
		{Table: "email_accounts", Column: "id", Key: "email_account_id", ResetColumns: []string{"transport_generation"}, LockNamespaces: []int64{repository.SendResultMailboxLockNamespace, repository.MailTransportLockNamespace}},
		{Table: "email_account_transport_recovery", Column: "email_account_id", Key: "email_account_id"},
	}
}

// NormalizeGroups validates the selection and closes over group dependencies.
func NormalizeGroups(groups []models.OrgDataGroup) []models.OrgDataGroup {
	if len(groups) == 0 {
		return append([]models.OrgDataGroup(nil), models.AllOrgDataGroups...)
	}

	valid := make(map[models.OrgDataGroup]bool, len(models.AllOrgDataGroups))
	for _, g := range models.AllOrgDataGroups {
		valid[g] = true
	}

	requires := models.GroupRequirements()
	seen := map[models.OrgDataGroup]bool{models.OrgDataGroupCore: true}
	queue := append([]models.OrgDataGroup(nil), groups...)
	for len(queue) > 0 {
		g := queue[0]
		queue = queue[1:]
		if seen[g] || !valid[g] {
			continue
		}
		seen[g] = true
		queue = append(queue, requires[g]...)
	}

	// Emit in catalog order so the result is stable whatever order the caller
	// asked in, which keeps the job row and the manifest comparable.
	out := make([]models.OrgDataGroup, 0, len(seen))
	for _, g := range models.AllOrgDataGroups {
		if seen[g] {
			out = append(out, g)
		}
	}
	return out
}
