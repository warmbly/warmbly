package repository

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/email"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/emailverify"
	"github.com/warmbly/warmbly/internal/pkg/encrypt"
	"github.com/warmbly/warmbly/internal/utils"
	"github.com/warmbly/warmbly/internal/utils/paging"
)

type ContactRepository interface {
	Add(ctx context.Context, userID string, orgID uuid.UUID, contacts []models.AddContact) ([]models.Contact, *errx.Error)
	GetByID(ctx context.Context, contactID uuid.UUID) (*models.Contact, *errx.Error)
	GetByEmailAndOrganization(ctx context.Context, organizationID uuid.UUID, email string) (*models.Contact, *errx.Error)
	// GetByThreadAndOrganization is the lead of the campaign send a unibox thread answers; (nil, nil) when none.
	GetByThreadAndOrganization(ctx context.Context, organizationID uuid.UUID, thread models.ContactLookupThread) (*models.Contact, *errx.Error)
	// GetByIDsAndOrganization fetches the org's contacts for a set of IDs. Used
	// by the synchronous "push to CRM" action so a member can only push contacts
	// that belong to their organization. Foreign/missing IDs are omitted.
	GetByIDsAndOrganization(ctx context.Context, organizationID uuid.UUID, ids []uuid.UUID) ([]models.Contact, *errx.Error)
	// OwnerUserID returns the user that owns a contact (contacts.user_id), used
	// to route a per-user realtime event (e.g. "a lead booked a meeting"). nil
	// when the contact is missing or not in the org.
	OwnerUserID(ctx context.Context, organizationID, contactID uuid.UUID) (*uuid.UUID, error)

	// Pre-send email verification round-trip. UpdateContactVerification stores
	// the outcome of a verify pass; ListUnverifiedContacts returns contacts that
	// have never been conclusively checked (status 'unknown', never verified) so
	// the batch scheduler can work them off a cap per tick.
	// checkStatus is what the check said before evidence was applied, and
	// requestedAt the member request it answers, if any.
	UpdateContactVerification(ctx context.Context, contactID uuid.UUID, res emailverify.Result, checkStatus emailverify.Status, requestedAt *time.Time) *errx.Error
	// ListVerificationCandidates returns contacts due for a check: those a
	// member asked to re-check first, then never checked, or checked long
	// enough ago that the verdict has aged out. Manual verdicts are only
	// candidates on request. Oldest first.
	ListVerificationCandidates(ctx context.Context, limit int) ([]VerificationCandidate, *errx.Error)
	// SetContactsVerification stores one verdict on many of the org's contacts
	// (a manual "mark deliverable"). Returns how many rows changed.
	SetContactsVerification(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID, w models.ContactVerificationWrite) (int, *errx.Error)
	// RequestContactsVerification queues a re-check of the org's listed
	// contacts ahead of the backlog, leaving their current verdict standing
	// until it lands. Returns how many rows changed.
	RequestContactsVerification(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) (int, *errx.Error)
	// UndeliverableLeadIDs lists the campaign's leads verification refused.
	UndeliverableLeadIDs(ctx context.Context, orgID, campaignID uuid.UUID) ([]uuid.UUID, *errx.Error)
	// VerificationCounts is the org's contacts by verdict.
	VerificationCounts(ctx context.Context, orgID uuid.UUID) (models.ContactVerificationCounts, *errx.Error)
	// ListMailHostPending returns contacts whose inbox host the provider sweep
	// has not detected, never-checked first. Instance-wide: control plane only.
	ListMailHostPending(ctx context.Context, limit int) ([]ContactMailHostPending, error)
	// SetContactMailHosts stores the sweep's results and returns the
	// organizations whose contacts changed.
	SetContactMailHosts(ctx context.Context, results []ContactMailHostResult) ([]uuid.UUID, error)
	// ListLocationPending returns contacts whose location inputs changed since
	// the location sweep read them. Instance-wide: control plane only.
	ListLocationPending(ctx context.Context, limit int) ([]ContactLocationPending, error)
	// SetContactLocations stores the sweep's answers and returns the
	// organizations whose contacts it answered.
	SetContactLocations(ctx context.Context, results []ContactLocationResult) ([]uuid.UUID, error)
	GetByEmailsAndUser(ctx context.Context, userID uuid.UUID, emails []string) (map[string]models.Contact, *errx.Error)
	// ImportLookup resolves an import's addresses: the workspace's contact for
	// each it already has, and the ones the importing member holds as a
	// contact in another workspace, which the per-member unique index keeps
	// from being created here.
	ImportLookup(ctx context.Context, orgID, userID uuid.UUID, emails []string) (map[string]uuid.UUID, map[string]bool, *errx.Error)
	// ImportUpdate enriches existing contacts from imported rows in one
	// transaction: non-empty values win, blanks never erase. found[i] is false
	// when rows[i]'s contact is no longer in the workspace.
	ImportUpdate(ctx context.Context, orgID uuid.UUID, rows []ContactImportUpdate) ([]bool, *errx.Error)
	// ResolveCategoryNames maps category titles (as typed in an imported file)
	// to the workspace's category IDs, creating the ones that don't exist yet.
	// Keys of the returned map are the lowercased titles.
	ResolveCategoryNames(ctx context.Context, orgID, userID uuid.UUID, names []string) (map[string]uuid.UUID, *errx.Error)
	Search(ctx context.Context, userID string, category *string, cursor *paging.SortCursor, filters models.SearchContacts, limit int32) (*models.ContactsResult, *errx.Error)
	// SearchIDs returns the ids of every contact matching the same request
	// Search runs, capped at max+1 rows so the caller can tell "exactly max"
	// from "more than max". Backs the dashboard's "select all matching" bulk
	// actions, which name a filter instead of listing ids.
	SearchIDs(ctx context.Context, orgID string, filters models.SearchContacts, max int) ([]uuid.UUID, *errx.Error)
	// SearchCounts returns org-wide contact facet totals for the browse
	// sidebar (independent of any search filters), mirroring campaigns-overview.
	SearchCounts(ctx context.Context, orgID string) (*models.ContactsCounts, *errx.Error)
	// CampaignLeadCounts returns per-status lead totals for one campaign (the
	// Leads-view scope chips), independent of the request's lead_status filter.
	CampaignLeadCounts(ctx context.Context, orgID, campaignID string) (*models.CampaignLeadCounts, *errx.Error)
	ExportAll(ctx context.Context, orgID string, filters *models.SearchContacts, contactIDs []string, max int) ([]models.Contact, *errx.Error)
	BulkUpdate(ctx context.Context, userID string, orgID uuid.UUID, data *models.BulkEditContactsData) ([]models.Contact, *errx.Error)
	Update(ctx context.Context, userID, contactID string, orgID uuid.UUID, data *models.UpdateContact) (*models.Contact, *errx.Error)
	// SetSubscribedByEmail flips the subscription flag on every contact in the
	// organization with that address; a recipient's own opt-out or
	// resubscribe is recorded on the contact as well as the suppression list.
	SetSubscribedByEmail(ctx context.Context, orgID uuid.UUID, email string, subscribed bool) error
	BulkDelete(ctx context.Context, userID string, orgID uuid.UUID, contactIDs []string) *errx.Error
	Delete(ctx context.Context, userID string, orgID uuid.UUID, contactID string) *errx.Error
	GetContactCount(ctx context.Context, orgID uuid.UUID) (int, *errx.Error)

	// DistinctCustomFieldKeys returns the org's distinct contact custom-field
	// keys, frequency-ranked (most common first) then alphabetical, capped at
	// 200. Powers the dashboard variable picker's real-field suggestions.
	DistinctCustomFieldKeys(ctx context.Context, orgID uuid.UUID) ([]string, error)

	// GetDetail supports user-only reads with nil orgID and skips organization-scoped joins.
	GetDetail(ctx context.Context, userID uuid.UUID, orgID *uuid.UUID, contactID uuid.UUID) (*models.ContactDetail, *errx.Error)
	ListSentEmails(ctx context.Context, orgID, contactID uuid.UUID, limit int, beforeSentAt *time.Time, beforeTaskID *uuid.UUID) (*models.ContactSentEmailsResult, *errx.Error)
	// ListTimeline is always scoped to the selected organization.
	ListTimeline(ctx context.Context, orgID, contactID uuid.UUID, limit int, cursor *models.ContactTimelineKey) (*models.ContactTimelineResult, *errx.Error)
	// ListCampaignStates returns the contact's campaigns with their flow,
	// this contact's progress on every step, and the derived lead status.
	ListCampaignStates(ctx context.Context, orgID, contactID uuid.UUID) ([]models.ContactCampaignState, *errx.Error)
}

type contactRepository struct {
	DB      *db.DB
	Encrypt *encrypt.Encrypter
}

func NewContactRepostory(db *db.DB) ContactRepository {
	return &contactRepository{
		DB: db,
	}
}

// parseUUIDList accepts string IDs from a JSON body and returns a
// deduped slice of uuid.UUIDs. Empty strings are skipped silently —
// they're a normal artifact of clients sending [""] to "clear" a list.
// A malformed (non-UUID) entry is a client bug worth surfacing as 400.
func parseUUIDList(raw []string) ([]uuid.UUID, *errx.Error) {
	if len(raw) == 0 {
		return nil, nil
	}
	seen := make(map[uuid.UUID]struct{}, len(raw))
	out := make([]uuid.UUID, 0, len(raw))
	for _, s := range raw {
		s = strings.TrimSpace(s)
		if s == "" {
			continue
		}
		id, err := uuid.Parse(s)
		if err != nil {
			return nil, errx.ErrUuid
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}
		out = append(out, id)
	}
	return out, nil
}

// normalizeCustomFields trims and collapses whitespace in every custom-field
// key, then rejects the map if any key is still unusable. Keys are user data
// (CSV headers, API payloads) so " Company Mobile" and "Company Mobile" must
// land on the same JSONB key instead of splitting the field in two.
func normalizeCustomFields(in map[string]string) (map[string]string, *errx.Error) {
	if len(in) == 0 {
		return map[string]string{}, nil
	}
	out := make(map[string]string, len(in))
	for k, v := range in {
		key := utils.NormalizeJSONKey(k)
		if !utils.IsValidJSONKey(key) {
			return nil, errx.New(errx.BadRequest,
				"invalid custom field name "+strconv.Quote(k)+": "+utils.JSONKeyRules)
		}
		out[key] = v
	}
	return out, nil
}

// orgAddressHolders maps each address the organization already holds to the
// member whose contact it is, preferring the caller's own copy.
func orgAddressHolders(ctx context.Context, tx pgx.Tx, orgID uuid.UUID, userID string, leads []models.AddContact) (map[string]string, *errx.Error) {
	emails := make([]string, 0, len(leads))
	for i := range leads {
		emails = append(emails, leads[i].Email)
	}
	const query = `
		SELECT DISTINCT ON (LOWER(email)) LOWER(email), user_id::text
		FROM contacts
		WHERE organization_id = $1 AND email <> '' AND LOWER(email) = ANY($2::text[])
		ORDER BY LOWER(email), (user_id::text = $3) DESC, created_at ASC, id ASC`
	rows, err := tx.Query(ctx, query, orgID, emails, userID)
	if err != nil {
		db.CaptureError(err, query, nil, "orgAddressHolders query")
		return nil, errx.InternalError()
	}
	defer rows.Close()
	out := make(map[string]string, len(emails))
	for rows.Next() {
		var addr, holder string
		if err := rows.Scan(&addr, &holder); err != nil {
			db.CaptureError(err, query, nil, "orgAddressHolders scan")
			return nil, errx.InternalError()
		}
		out[addr] = holder
	}
	if err := rows.Err(); err != nil {
		db.CaptureError(err, query, nil, "orgAddressHolders rows")
		return nil, errx.InternalError()
	}
	return out, nil
}

// Omit the column for enrichment so only an explicit choice supersedes a suppression.
func subscriptionAssignment(subscribed *bool) string {
	if subscribed == nil {
		return ""
	}
	if *subscribed {
		return "subscribed = TRUE,"
	}
	return "subscribed = FALSE,"
}

func (r *contactRepository) Add(ctx context.Context, userID string, orgID uuid.UUID, contacts []models.AddContact) ([]models.Contact, *errx.Error) {
	// Validate userID up front. The handler should have caught a
	// malformed JWT subject, but a defensive check here keeps any
	// invalid value from blowing up pgx as "InternalError 500".
	if _, perr := uuid.Parse(userID); perr != nil {
		return nil, errx.ErrUuid
	}

	// Normalize + validate every contact before opening a transaction.
	// Catching bad input here lets us return 400 instead of letting
	// pgx fail mid-batch (which used to surface as a generic 500).
	normalized := make([]models.AddContact, 0, len(contacts))
	campaignIDs := make([][]uuid.UUID, 0, len(contacts))
	categoryIDs := make([][]uuid.UUID, 0, len(contacts))
	segmentIDs := make([][]uuid.UUID, 0, len(contacts))
	socials := make([]contactSocialPatch, 0, len(contacts))
	for _, lead := range contacts {
		// Normalize, not just trim: mail.ParseAddress accepts
		// `Dana Reyes <dana@acme.com>` and the whole string used to be stored
		// as the recipient address, which sends to nobody. The edit path
		// normalizes the same way, so the two cannot disagree about what an
		// address is.
		social, xerr := parseContactSocial(lead.Social, lead.CustomFields)
		if xerr != nil {
			return nil, xerr
		}
		addr, ok := email.Normalize(lead.Email)
		if !ok && !(config.ContactsWithoutEmail && strings.TrimSpace(lead.Email) == "" && len(social.set) > 0) {
			return nil, errx.ErrEmail
		}
		lead.Email = addr
		lead.FirstName = strings.TrimSpace(lead.FirstName)
		lead.LastName = strings.TrimSpace(lead.LastName)
		lead.Company = strings.TrimSpace(lead.Company)
		lead.Phone = strings.TrimSpace(lead.Phone)

		// JSONB column is NOT NULL; encoding a nil map sends NULL.
		// Replace nil with an empty map so the INSERT can't violate
		// the constraint.
		if lead.CustomFields == nil {
			lead.CustomFields = map[string]string{}
		}
		fields, xerr := normalizeCustomFields(lead.CustomFields)
		if xerr != nil {
			return nil, xerr
		}
		lead.CustomFields = fields

		// Approximate size check using JSON payload.
		data, jerr := json.Marshal(lead)
		if jerr != nil {
			return nil, errx.ErrContactSerialize
		}
		if len(data) > config.MaxContactSize {
			return nil, errx.ErrContactSize
		}

		// Parse + dedupe campaign IDs. Skip blanks. Invalid UUIDs are
		// a user error → 400, not a server crash.
		cidSet := make(map[uuid.UUID]struct{}, len(lead.Campaigns))
		cids := make([]uuid.UUID, 0, len(lead.Campaigns))
		for _, raw := range lead.Campaigns {
			raw = strings.TrimSpace(raw)
			if raw == "" {
				continue
			}
			cid, cerr := uuid.Parse(raw)
			if cerr != nil {
				return nil, errx.ErrUuid
			}
			if _, dup := cidSet[cid]; dup {
				continue
			}
			cidSet[cid] = struct{}{}
			cids = append(cids, cid)
		}

		// Parse + dedupe category IDs. Same rules as campaigns.
		catSet := make(map[uuid.UUID]struct{}, len(lead.Categories))
		cats := make([]uuid.UUID, 0, len(lead.Categories))
		for _, raw := range lead.Categories {
			raw = strings.TrimSpace(raw)
			if raw == "" {
				continue
			}
			cid, cerr := uuid.Parse(raw)
			if cerr != nil {
				return nil, errx.ErrUuid
			}
			if _, dup := catSet[cid]; dup {
				continue
			}
			catSet[cid] = struct{}{}
			cats = append(cats, cid)
		}

		// Parse + dedupe segment IDs. Same rules again; these become manual
		// include overrides written in this transaction, so a contact created
		// inside a segment cannot come back without it.
		segSet := make(map[uuid.UUID]struct{}, len(lead.Segments))
		segs := make([]uuid.UUID, 0, len(lead.Segments))
		for _, raw := range lead.Segments {
			raw = strings.TrimSpace(raw)
			if raw == "" {
				continue
			}
			sid, serr := uuid.Parse(raw)
			if serr != nil {
				return nil, errx.ErrUuid
			}
			if _, dup := segSet[sid]; dup {
				continue
			}
			segSet[sid] = struct{}{}
			segs = append(segs, sid)
		}

		// First-touch attribution. Every creation path stamps one; an empty
		// value is recorded honestly rather than guessed.
		if lead.Source == "" {
			lead.Source = models.ContactSourceUnknown
		}
		if !lead.Source.Valid() {
			return nil, errx.New(errx.BadRequest, "invalid contact source")
		}
		lead.SourceDetail = strings.TrimSpace(lead.SourceDetail)

		// A verdict the caller brought along, in any vocabulary we can read.
		if v, xerr := verificationFromRequest(lead.VerificationStatus, lead.VerificationProvider); xerr != nil {
			return nil, xerr
		} else if v != nil {
			lead.Verification = v
		}

		normalized = append(normalized, lead)
		campaignIDs = append(campaignIDs, cids)
		categoryIDs = append(categoryIDs, cats)
		segmentIDs = append(segmentIDs, segs)
		socials = append(socials, social)
	}

	tx, err := beginResultTx(ctx, r.DB)
	if err != nil {
		db.CaptureError(err, "", nil, "begin")
		return nil, errx.InternalError()
	}
	defer tx.Rollback(ctx)

	// The upsert's conflict target is per member, so an address another member
	// already holds in this workspace is written under that member's key and
	// updates their contact instead of creating a second one.
	holder, xerr := orgAddressHolders(ctx, tx, orgID, userID, normalized)
	if xerr != nil {
		return nil, xerr
	}

	// Upsert contacts in a single batch round-trip.
	insertBatch := pgx.Batch{}
	for _, lead := range normalized {
		owner := userID
		if h, ok := holder[lead.Email]; ok {
			owner = h
		}
		var vStatus, vSub, vReason, vProvider string
		if lead.Verification != nil {
			vStatus, vSub, vReason, vProvider = lead.Verification.Status, lead.Verification.SubStatus, lead.Verification.Reason, lead.Verification.Provider
		}
		insertBatch.Queue(
			`INSERT INTO contacts (
			 id, user_id, organization_id, first_name, last_name, email, company, phone, custom_fields, subscribed,
			 source, source_detail, first_seen_at,
			 verification_status, verification_sub_status, verification_reason, verification_provider,
			 verification_source, is_catch_all, verification_checked_at
			 ) VALUES (
			  gen_random_uuid(), $1, $2, $3, $4, LOWER($5), $6, $7, $8, COALESCE($9::boolean, TRUE),
			  $10, $11, NOW(),
			  COALESCE(NULLIF($12::text, ''), 'unknown'), $13, $14, $15,
			  CASE WHEN $12::text <> '' THEN 'imported' ELSE '' END,
			  ($13::text = 'catch_all'),
			  CASE WHEN $12::text <> '' THEN NOW() ELSE NULL END
			 )
			 ON CONFLICT (user_id, (LOWER(email))) WHERE email <> '' DO UPDATE SET
			  organization_id = COALESCE(contacts.organization_id, EXCLUDED.organization_id),
			  -- Enrich, never erase: a blank cell in a re-imported file must
			  -- not wipe a name we already have.
			  first_name = COALESCE(NULLIF(EXCLUDED.first_name, ''), contacts.first_name),
			  last_name = COALESCE(NULLIF(EXCLUDED.last_name, ''), contacts.last_name),
			  company = COALESCE(NULLIF(EXCLUDED.company, ''), contacts.company),
			  phone = COALESCE(NULLIF(EXCLUDED.phone, ''), contacts.phone),
			  custom_fields = contacts.custom_fields || EXCLUDED.custom_fields,
			  `+subscriptionAssignment(lead.Subscribed)+`
			  -- A verdict in the file replaces whatever was recorded; a file
			  -- without one leaves the existing verdict alone.
			  verification_status = CASE WHEN $12::text <> '' THEN $12 ELSE contacts.verification_status END,
			  verification_sub_status = CASE WHEN $12::text <> '' THEN $13 ELSE contacts.verification_sub_status END,
			  verification_reason = CASE WHEN $12::text <> '' THEN $14 ELSE contacts.verification_reason END,
			  verification_provider = CASE WHEN $12::text <> '' THEN $15 ELSE contacts.verification_provider END,
			  verification_source = CASE WHEN $12::text <> '' THEN 'imported' ELSE contacts.verification_source END,
			  is_catch_all = CASE WHEN $12::text <> '' THEN ($13::text = 'catch_all') ELSE contacts.is_catch_all END,
			  verification_checked_at = CASE WHEN $12::text <> '' THEN NOW() ELSE contacts.verification_checked_at END,
			  updated_at = NOW()
			 -- The unique index is per member, so the row it names can sit in
			 -- another workspace the member belongs to; only this one is written.
			 WHERE contacts.organization_id = EXCLUDED.organization_id
			 -- xmax = 0 only on a fresh row: the source is first-touch, so an
			 -- upsert that hit an existing contact is not a creation.
			 RETURNING id, first_name, last_name, email, company, phone, custom_fields, subscribed, updated_at, created_at, (xmax = 0)`,
			owner, orgID, lead.FirstName, lead.LastName, lead.Email, lead.Company, lead.Phone, lead.CustomFields,
			lead.Subscribed, string(lead.Source), lead.SourceDetail,
			vStatus, vSub, vReason, vProvider,
		)
	}

	br := tx.SendBatch(ctx, &insertBatch)

	ncontacts := make([]models.Contact, 0, len(normalized))
	var createdIDs []uuid.UUID
	created := make([]bool, 0, len(normalized))
	for range normalized {
		ncon := models.Contact{
			Campaigns:  []models.MiniCampaign{},
			Categories: []models.MiniCategory{},
			Subscribed: true,
		}
		var inserted bool
		if err := br.QueryRow().Scan(
			&ncon.ID, &ncon.FirstName, &ncon.LastName, &ncon.Email, &ncon.Company,
			&ncon.Phone, &ncon.CustomFields, &ncon.Subscribed, &ncon.UpdatedAt, &ncon.CreatedAt, &inserted,
		); err != nil {
			br.Close()
			// The address is this member's contact in another workspace.
			if errors.Is(err, pgx.ErrNoRows) {
				return nil, errx.ErrContactEmailTaken
			}
			db.CaptureError(err, "", nil, "batch queryrow")
			return nil, errx.InternalError()
		}
		// Defensive: backend code occasionally returns nil custom_fields
		// from older rows. Normalize for the JSON response.
		if ncon.CustomFields == nil {
			ncon.CustomFields = map[string]string{}
		}
		ncon.IsNew = inserted
		ncontacts = append(ncontacts, ncon)
		created = append(created, inserted)
		if inserted {
			createdIDs = append(createdIDs, ncon.ID)
		}
	}
	if err := br.Close(); err != nil {
		db.CaptureError(err, "", nil, "batch close")
		return nil, errx.InternalError()
	}
	for i := range ncontacts {
		if socials[i].empty() {
			continue
		}
		if err := writeContactSocial(ctx, tx, orgID, ncontacts[i].ID, socials[i], true); err != nil {
			return nil, errx.InternalError()
		}
	}
	attachContactSocialSlice(ctx, tx, &orgID, ncontacts)

	// Lifecycle events for the activity timeline, written in this transaction.
	actor := actorID(userID)
	var campaignLinks, categoryLinks []contactLink

	// Link campaigns. Original code's RETURNING clause referenced a
	// non-inserted table, which is invalid SQL; resolve by inserting
	// first, then SELECTing the name back from `campaigns` in a
	// separate statement. Scoped to the organization's campaigns, not the
	// caller's own: campaigns are org assets (issue #187).
	for i, cids := range campaignIDs {
		if len(cids) == 0 {
			continue
		}
		lrows, err := tx.Query(ctx, `
			INSERT INTO campaign_leads (contact_id, campaign_id)
			SELECT $1, c.id
			FROM   campaigns c
			WHERE  c.id = ANY($2) AND c.organization_id = $3
			ON CONFLICT (campaign_id, contact_id) DO NOTHING
			RETURNING campaign_id
		`, ncontacts[i].ID, cids, orgID)
		if err != nil {
			db.CaptureError(err, "", nil, "campaign_leads insert")
			return nil, errx.InternalError()
		}
		added, err := collectLinks(lrows, ncontacts[i].ID)
		if err != nil {
			db.CaptureError(err, "", nil, "campaign_leads returning")
			return nil, errx.InternalError()
		}
		campaignLinks = append(campaignLinks, added...)
		// A hand-picked add ends a manual removal, as the bulk add does.
		if _, err := tx.Exec(ctx, `DELETE FROM campaign_lead_removals WHERE contact_id = $1 AND campaign_id = ANY($2)
			AND campaign_id IN (SELECT id FROM campaigns WHERE organization_id = $3)`, ncontacts[i].ID, cids, orgID); err != nil {
			db.CaptureError(err, "", nil, "campaign_lead_removals clear")
			return nil, errx.InternalError()
		}
		// It also claims a lead a linked segment had enrolled, so detaching
		// that segment later does not withdraw somebody's hand-picked lead.
		if _, err := tx.Exec(ctx, claimLeadsManualSQL, cids, []uuid.UUID{ncontacts[i].ID}, orgID); err != nil {
			db.CaptureError(err, "", nil, "campaign_leads claim")
			return nil, errx.InternalError()
		}
		// A contact created from a campaign's Leads tab is attributed to that
		// campaign by name, resolved here rather than trusted from the client.
		if created[i] && normalized[i].Source == models.ContactSourceCampaign && normalized[i].SourceDetail == "" && len(added) > 0 {
			if _, err := tx.Exec(ctx, `
				UPDATE contacts SET source_detail = cam.name
				FROM   campaigns cam
				WHERE  contacts.id = $1 AND cam.id = $2
			`, ncontacts[i].ID, added[0].LinkID); err != nil {
				db.CaptureError(err, "", nil, "source_detail from campaign")
				return nil, errx.InternalError()
			}
		}

		rows, err := tx.Query(ctx, `
			SELECT c.id, c.name
			FROM   campaigns c
			JOIN   campaign_leads cl ON cl.campaign_id = c.id
			WHERE  cl.contact_id = $1 AND c.organization_id = $2
		`, ncontacts[i].ID, orgID)
		if err != nil {
			db.CaptureError(err, "", nil, "campaign_leads select")
			return nil, errx.InternalError()
		}
		linked := make([]models.MiniCampaign, 0)
		for rows.Next() {
			var mc models.MiniCampaign
			if err := rows.Scan(&mc.ID, &mc.Name); err != nil {
				rows.Close()
				db.CaptureError(err, "", nil, "campaign scan")
				return nil, errx.InternalError()
			}
			linked = append(linked, mc)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			db.CaptureError(err, "", nil, "campaign rows")
			return nil, errx.InternalError()
		}
		ncontacts[i].Campaigns = linked
	}

	// Link categories. Scoped to the workspace's own categories so a
	// malicious or stale ID can't attach foreign data.
	for i, cats := range categoryIDs {
		if len(cats) == 0 {
			continue
		}
		crows, err := tx.Query(ctx, `
			INSERT INTO contact_categories (contact_id, category_id)
			SELECT $1, cat.id
			FROM   categories cat
			WHERE  cat.id = ANY($2) AND cat.organization_id = $3
			ON CONFLICT (contact_id, category_id) DO NOTHING
			RETURNING category_id
		`, ncontacts[i].ID, cats, orgID)
		if err != nil {
			db.CaptureError(err, "", nil, "contact_categories insert")
			return nil, errx.InternalError()
		}
		added, err := collectLinks(crows, ncontacts[i].ID)
		if err != nil {
			db.CaptureError(err, "", nil, "contact_categories returning")
			return nil, errx.InternalError()
		}
		categoryLinks = append(categoryLinks, added...)

		rows, err := tx.Query(ctx, `
			SELECT cat.id, cat.title, cat.color
			FROM   categories cat
			JOIN   contact_categories cc ON cc.category_id = cat.id
			WHERE  cc.contact_id = $1 AND cat.organization_id = $2
			ORDER BY cat.position ASC, cat.title ASC
		`, ncontacts[i].ID, orgID)
		if err != nil {
			db.CaptureError(err, "", nil, "contact_categories select")
			return nil, errx.InternalError()
		}
		linked := make([]models.MiniCategory, 0)
		for rows.Next() {
			var mc models.MiniCategory
			if err := rows.Scan(&mc.ID, &mc.Title, &mc.Color); err != nil {
				rows.Close()
				db.CaptureError(err, "", nil, "category scan")
				return nil, errx.InternalError()
			}
			linked = append(linked, mc)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			db.CaptureError(err, "", nil, "category rows")
			return nil, errx.InternalError()
		}
		ncontacts[i].Categories = linked
	}

	// Pin into segments, in the same transaction as the contact itself: a
	// failed override write must not answer with a contact that quietly never
	// joined the segment it was created in (issue #285). Scoped to the org, so
	// a foreign segment id links nothing.
	for i, segs := range segmentIDs {
		if len(segs) == 0 {
			continue
		}
		tag, err := tx.Exec(ctx, `
			INSERT INTO segment_members (segment_id, contact_id, mode)
			SELECT s.id, $1, 'include'
			FROM   segments s
			WHERE  s.id = ANY($2) AND s.organization_id = $3
			ON CONFLICT (segment_id, contact_id) DO UPDATE SET mode = EXCLUDED.mode, created_at = now()
		`, ncontacts[i].ID, segs, orgID)
		if err != nil {
			db.CaptureError(err, "", nil, "segment_members insert")
			return nil, errx.InternalError()
		}
		// One row per requested segment, since `segs` is deduplicated and a
		// conflicting row still counts as affected. Fewer means a segment was
		// deleted between the service's check and this statement, so the
		// create is rolled back rather than answered without the membership.
		if int(tag.RowsAffected()) != len(segs) {
			return nil, errx.New(errx.BadRequest, "a selected segment does not exist")
		}
	}

	if err := logContactCreated(ctx, tx, orgID, actor, createdIDs); err != nil {
		db.CaptureError(err, "", nil, "contact_created activity")
		return nil, errx.InternalError()
	}
	if err := logCampaignLinks(ctx, tx, orgID, actor, models.ActivityCampaignAdded, campaignLinks); err != nil {
		db.CaptureError(err, "", nil, "campaign_added activity")
		return nil, errx.InternalError()
	}
	if err := logCategoryLinks(ctx, tx, orgID, actor, models.ActivityCategoryAdded, categoryLinks); err != nil {
		db.CaptureError(err, "", nil, "category_added activity")
		return nil, errx.InternalError()
	}

	if err := tx.Commit(ctx); err != nil {
		db.CaptureError(err, "", nil, "commit")
		return nil, errx.InternalError()
	}

	return ncontacts, nil
}

// GetByID retrieves a contact by ID without requiring userID (for internal service use)
func (r *contactRepository) GetByID(ctx context.Context, contactID uuid.UUID) (*models.Contact, *errx.Error) {
	query := `
		SELECT
			c.id, c.first_name, c.last_name, c.email, c.company, c.phone,
			c.custom_fields, c.subscribed, c.updated_at, c.created_at,
			c.verification_status, c.verification_reason, c.is_catch_all, c.verification_checked_at,
			c.verification_source, c.verification_provider, c.verification_sub_status, c.verification_confidence,
			c.verification_requested_at, c.mail_host, c.esp_provider, c.esp_resolved_at
		FROM contacts c
		WHERE c.id = $1
	`

	var contact models.Contact
	err := resultDB(ctx, r.DB).QueryRow(ctx, query, contactID).Scan(
		&contact.ID, &contact.FirstName, &contact.LastName, &contact.Email,
		&contact.Company, &contact.Phone, &contact.CustomFields, &contact.Subscribed,
		&contact.UpdatedAt, &contact.CreatedAt,
		&contact.VerificationStatus, &contact.VerificationReason, &contact.IsCatchAll, &contact.VerificationCheckedAt,
		&contact.VerificationSource, &contact.VerificationProvider, &contact.VerificationSubStatus, &contact.VerificationConfidence,
		&contact.VerificationRequestedAt, &contact.MailHost, &contact.ESPProvider, &contact.ESPResolvedAt,
	)
	if err != nil {
		if err == pgx.ErrNoRows {
			return nil, errx.ErrNotFound
		}
		db.CaptureError(err, query, []any{contactID}, "queryrow")
		return nil, errx.InternalError()
	}

	contact.Campaigns = []models.MiniCampaign{}
	contact.Categories = []models.MiniCategory{}
	attachContactSocial(ctx, resultDB(ctx, r.DB), nil, []*models.Contact{&contact})
	return &contact, nil
}

// ContactMailHostPending is one contact the provider sweep has to look at.
type ContactMailHostPending struct {
	ID    uuid.UUID
	Email string
}

// ContactMailHostResult is the sweep's answer for one contact. Email is the
// address it was resolved for, so an address changed meanwhile is left alone.
type ContactMailHostResult struct {
	ID       uuid.UUID
	Email    string
	MailHost string
	ESP      string
	// Transient marks a lookup that failed and should be retried soon.
	Transient bool
}

func (r *contactRepository) ListMailHostPending(ctx context.Context, limit int) ([]ContactMailHostPending, error) {
	query := `
		SELECT id, email
		FROM contacts
		WHERE mail_host = ''
		  AND (esp_resolved_at IS NULL OR esp_resolved_at < NOW() - make_interval(days => $2))
		ORDER BY esp_resolved_at NULLS FIRST
		LIMIT $1
	`
	rows, err := resultDB(ctx, r.DB).Query(ctx, query, limit, config.ContactMailHostRecheckDays)
	if err != nil {
		db.CaptureError(err, query, []any{limit}, "query")
		return nil, err
	}
	defer rows.Close()
	var out []ContactMailHostPending
	for rows.Next() {
		var p ContactMailHostPending
		if err := rows.Scan(&p.ID, &p.Email); err != nil {
			return nil, err
		}
		out = append(out, p)
	}
	return out, rows.Err()
}

func (r *contactRepository) SetContactMailHosts(ctx context.Context, results []ContactMailHostResult) ([]uuid.UUID, error) {
	if len(results) == 0 {
		return nil, nil
	}
	ids := make([]uuid.UUID, len(results))
	emails := make([]string, len(results))
	hosts := make([]string, len(results))
	esps := make([]string, len(results))
	transient := make([]bool, len(results))
	for i, res := range results {
		ids[i], emails[i], hosts[i], esps[i], transient[i] = res.ID, res.Email, res.MailHost, res.ESP, res.Transient
	}
	// A transient failure is stamped as checked long enough ago that the
	// pending read offers it again after the retry delay, not the recheck window.
	query := `
		WITH u AS (
			SELECT * FROM unnest($1::uuid[], $2::text[], $3::text[], $4::text[], $5::bool[])
				AS t(id, email, mail_host, esp, transient)
		), changed AS (
			UPDATE contacts c
			SET mail_host = u.mail_host,
			    esp_provider = u.esp,
			    esp_resolved_at = CASE WHEN u.transient
			        THEN NOW() - make_interval(days => $6) + make_interval(mins => $7)
			        ELSE NOW() END
			FROM u
			WHERE c.id = u.id AND c.email = u.email AND c.mail_host = ''
			RETURNING c.organization_id, (u.mail_host <> '') AS found
		)
		SELECT DISTINCT organization_id FROM changed
		WHERE found AND organization_id IS NOT NULL
	`
	args := []any{ids, emails, hosts, esps, transient, config.ContactMailHostRecheckDays, config.ContactMailHostRetryMinutes}
	rows, err := resultDB(ctx, r.DB).Query(ctx, query, args...)
	if err != nil {
		db.CaptureError(err, query, nil, "query")
		return nil, err
	}
	defer rows.Close()
	var orgs []uuid.UUID
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		orgs = append(orgs, id)
	}
	return orgs, rows.Err()
}

// ContactLocationPending is one contact whose location inputs changed since
// the location sweep last read them. Fingerprint is those inputs' hash now.
type ContactLocationPending struct {
	ID           uuid.UUID
	CustomFields map[string]string
	Phone        string
	Email        string
	Fingerprint  string
}

// ContactLocationResult is the sweep's answer for one contact. It lands only
// while the contact's inputs still hash to Fingerprint.
type ContactLocationResult struct {
	ID          uuid.UUID
	Fingerprint string
	Timezone    string
	Country     string
	Source      string
}

// contactLocationStale matches idx_contacts_location_pending's predicate
// exactly, so the planner reads the pending set from that index.
const contactLocationStale = `location_fingerprint IS DISTINCT FROM contact_location_fingerprint(custom_fields, phone, email)`

func (r *contactRepository) ListLocationPending(ctx context.Context, limit int) ([]ContactLocationPending, error) {
	query := `
		SELECT id, custom_fields, phone, email, contact_location_fingerprint(custom_fields, phone, email)
		FROM contacts
		WHERE ` + contactLocationStale + `
		LIMIT $1
	`
	rows, err := resultDB(ctx, r.DB).Query(ctx, query, limit)
	if err != nil {
		db.CaptureError(err, query, []any{limit}, "query")
		return nil, err
	}
	defer rows.Close()
	var out []ContactLocationPending
	for rows.Next() {
		var p ContactLocationPending
		var raw []byte
		if err := rows.Scan(&p.ID, &raw, &p.Phone, &p.Email, &p.Fingerprint); err != nil {
			return nil, err
		}
		p.CustomFields = decodeLocationFields(raw)
		out = append(out, p)
	}
	return out, rows.Err()
}

// decodeLocationFields reads custom fields leniently: a value that is not a
// string (an imported number or nested object) is skipped, not fatal.
func decodeLocationFields(raw []byte) map[string]string {
	var loose map[string]any
	if err := json.Unmarshal(raw, &loose); err != nil {
		return nil
	}
	out := make(map[string]string, len(loose))
	for k, v := range loose {
		if s, ok := v.(string); ok {
			out[k] = s
		}
	}
	return out
}

// SetContactLocations stores the sweep's answers and returns the
// organizations whose contacts it answered, so their lists and lead counts refresh.
func (r *contactRepository) SetContactLocations(ctx context.Context, results []ContactLocationResult) ([]uuid.UUID, error) {
	if len(results) == 0 {
		return nil, nil
	}
	ids := make([]uuid.UUID, len(results))
	prints := make([]string, len(results))
	zones := make([]string, len(results))
	countries := make([]string, len(results))
	sources := make([]string, len(results))
	for i, res := range results {
		ids[i], prints[i], zones[i], countries[i], sources[i] = res.ID, res.Fingerprint, res.Timezone, res.Country, res.Source
	}
	query := `
		WITH u AS (
			SELECT * FROM unnest($1::uuid[], $2::text[], $3::text[], $4::text[], $5::text[])
				AS t(id, fingerprint, tz, country, source)
		), changed AS (
			UPDATE contacts c
			SET location_timezone = u.tz,
			    location_country = u.country,
			    location_source = u.source,
			    location_fingerprint = u.fingerprint
			FROM u
			WHERE c.id = u.id
			  AND contact_location_fingerprint(c.custom_fields, c.phone, c.email) = u.fingerprint
			RETURNING c.organization_id
		)
		SELECT DISTINCT organization_id FROM changed
		WHERE organization_id IS NOT NULL
	`
	rows, err := resultDB(ctx, r.DB).Query(ctx, query, ids, prints, zones, countries, sources)
	if err != nil {
		db.CaptureError(err, query, nil, "query")
		return nil, err
	}
	defer rows.Close()
	var orgs []uuid.UUID
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		orgs = append(orgs, id)
	}
	return orgs, rows.Err()
}

// UpdateContactVerification stores the outcome of a verification pass on the
// contact. It is keyed only by contact id (the verifier runs in the control
// plane, not in a user request) and is a no-op-safe single UPDATE.
func (r *contactRepository) SetSubscribedByEmail(ctx context.Context, orgID uuid.UUID, email string, subscribed bool) error {
	_, err := resultDB(ctx, r.DB).Exec(ctx,
		`UPDATE contacts SET subscribed = $3, updated_at = NOW()
		 WHERE organization_id = $1 AND email <> '' AND LOWER(email) = LOWER($2) AND (subscribed IS DISTINCT FROM $3 OR subscription_suppression_id IS NOT NULL)`,
		orgID, email, subscribed)
	return err
}

func (r *contactRepository) UpdateContactVerification(ctx context.Context, contactID uuid.UUID, res emailverify.Result, checkStatus emailverify.Status, requestedAt *time.Time) *errx.Error {
	status := string(res.Status)
	if status == "" {
		status = string(emailverify.StatusUnknown)
	}
	checkedAt := res.CheckedAt
	if checkedAt.IsZero() {
		checkedAt = time.Now().UTC()
	}
	provider := res.Provider
	if provider == "" {
		provider = emailverify.ProviderBuiltin
	}
	source := models.VerificationSourceProvider
	if provider == emailverify.ProviderBuiltin {
		source = models.VerificationSourceProbe
	}
	if checkStatus == "" {
		checkStatus = emailverify.Status(status)
	}

	// Only the request this check answers is cleared, and a manual verdict set
	// while it ran is not overwritten.
	query := `
		UPDATE contacts
		SET verification_status = $2,
		    verification_reason = $3,
		    is_catch_all = $4,
		    verification_checked_at = $5,
		    verification_source = $6,
		    verification_provider = $7,
		    verification_sub_status = $8,
		    verification_confidence = $9,
		    verification_check_status = $10,
		    verification_requested_at = CASE
		        WHEN verification_requested_at IS NOT DISTINCT FROM $11::timestamptz THEN NULL
		        ELSE verification_requested_at END,
		    updated_at = NOW()
		WHERE id = $1
		  AND (verification_source <> 'manual' OR ($11::timestamptz IS NOT NULL AND verification_requested_at IS NOT NULL))
	`
	params := []any{contactID, status, res.Reason, res.IsCatchAll, checkedAt, source, provider, string(res.SubStatus), res.Confidence, string(checkStatus), requestedAt}
	cmd, err := resultDB(ctx, r.DB).Exec(ctx, query, params...)
	if err != nil {
		db.CaptureError(err, query, params, "exec")
		return errx.InternalError()
	}
	if cmd.RowsAffected() == 0 {
		return errx.ErrNotFound
	}
	return nil
}

// VerificationCandidate is one contact due for a verification check.
type VerificationCandidate struct {
	ID             uuid.UUID
	OrganizationID uuid.UUID
	Email          string
	// RequestedAt is the member request this check answers; nil for the
	// scheduler's own backlog.
	RequestedAt *time.Time
}

// ListVerificationCandidates returns up to `limit` contacts due for a check.
// A member's request comes first and is answered whatever the verdict, its
// age or the evidence behind it: they asked. Then never-checked contacts,
// then verdicts older than their shelf life: an unknown verdict is retried
// after config.VerificationUnknownRecheckDays, everything else after
// config.VerificationRecheckDays. Manual verdicts are never re-checked unasked.
//
// A built-in verdict that predates a connected verifier is reopened once, so
// connecting one actually reaches the addresses it was connected for.
func (r *contactRepository) ListVerificationCandidates(ctx context.Context, limit int) ([]VerificationCandidate, *errx.Error) {
	if limit <= 0 {
		limit = 100
	}
	// Requests take at most half a batch first, so one workspace's bulk
	// re-verify cannot hold every other workspace's new contacts back.
	requestedQuery := `
		SELECT c.id, c.organization_id, c.email, c.verification_requested_at
		FROM contacts c
		WHERE c.verification_requested_at IS NOT NULL
		  AND c.organization_id IS NOT NULL
		ORDER BY c.verification_requested_at ASC, c.id
		LIMIT $1 OFFSET $2
	`
	out := make([]VerificationCandidate, 0, limit)
	if xerr := r.scanVerificationCandidates(ctx, requestedQuery, []any{(limit + 1) / 2, 0}, &out); xerr != nil {
		return nil, xerr
	}
	requested := len(out)

	// Each reason a contact is due is its own index-bounded arm, so a pass
	// with nothing due reads a few index pages rather than every contact.
	const due = `
		SELECT c.id, c.organization_id, c.email, c.verification_requested_at,
		       c.verification_checked_at, c.created_at
		FROM contacts c`
	const eligible = `
		  AND c.organization_id IS NOT NULL
		  AND c.verification_requested_at IS NULL
		  AND c.verification_source <> 'manual'
		  -- Real mail seen recently excuses the address from a check.
		  AND (c.verification_evidence_at IS NULL OR c.verification_evidence_at < NOW() - make_interval(days => $4))
		ORDER BY c.verification_checked_at ASC NULLS FIRST, c.created_at ASC
		LIMIT $1`
	query := `
		SELECT id, organization_id, email, verification_requested_at FROM (
		  (` + due + `
		   WHERE c.verification_checked_at IS NULL` + eligible + `)
		  UNION
		  (` + due + `
		   WHERE c.verification_checked_at < NOW() - make_interval(days => LEAST($2::int, $3::int))
		     AND ((c.verification_status = 'unknown' AND c.verification_checked_at < NOW() - make_interval(days => $2))
		          OR c.verification_checked_at < NOW() - make_interval(days => $3))` + eligible + `)
		  UNION
		  -- A built-in verdict reached before the workspace connected a
		  -- verifier was reached without it; re-check once rather than after
		  -- the shelf life. Only the built-in probe's verdicts: one a paid
		  -- verifier already produced is a real answer, and re-checking it
		  -- because another verifier was connected spends a credit for
		  -- nothing.
		  (SELECT d.* FROM integration_connections ic
		   CROSS JOIN LATERAL (` + due + `
		     WHERE c.organization_id = ic.organization_id
		       AND c.verification_provider = $6
		       AND c.verification_checked_at < ic.created_at` + eligible + `) d
		   WHERE ic.provider = ANY($5) AND ic.status <> 'disconnected')
		) due
		ORDER BY verification_checked_at ASC NULLS FIRST, created_at ASC
		LIMIT $1
	`
	providers := make([]string, 0, len(models.VerificationProviders))
	for _, p := range models.VerificationProviders {
		providers = append(providers, string(p))
	}
	params := []any{
		limit - len(out), config.VerificationUnknownRecheckDays, config.VerificationRecheckDays,
		config.VerificationEvidenceFreshDays, providers, emailverify.ProviderBuiltin,
	}
	if xerr := r.scanVerificationCandidates(ctx, query, params, &out); xerr != nil {
		return nil, xerr
	}
	// Room the backlog left goes back to requests.
	if len(out) < limit && requested == (limit+1)/2 {
		if xerr := r.scanVerificationCandidates(ctx, requestedQuery, []any{limit - len(out), requested}, &out); xerr != nil {
			return nil, xerr
		}
	}
	return out, nil
}

func (r *contactRepository) scanVerificationCandidates(ctx context.Context, query string, params []any, out *[]VerificationCandidate) *errx.Error {
	rows, err := resultDB(ctx, r.DB).Query(ctx, query, params...)
	if err != nil {
		db.CaptureError(err, query, params, "query")
		return errx.InternalError()
	}
	defer rows.Close()
	for rows.Next() {
		var c VerificationCandidate
		if err := rows.Scan(&c.ID, &c.OrganizationID, &c.Email, &c.RequestedAt); err != nil {
			db.CaptureError(err, "", nil, "ListVerificationCandidates scan")
			return errx.InternalError()
		}
		*out = append(*out, c)
	}
	if err := rows.Err(); err != nil {
		db.CaptureError(err, "", nil, "ListVerificationCandidates rows")
		return errx.InternalError()
	}
	return nil
}

// SetContactsVerification writes one verdict onto the org's listed contacts.
func (r *contactRepository) SetContactsVerification(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID, w models.ContactVerificationWrite) (int, *errx.Error) {
	if len(ids) == 0 {
		return 0, nil
	}
	query := `
		UPDATE contacts
		SET verification_status = $3,
		    verification_sub_status = $4,
		    verification_reason = $5,
		    verification_provider = $6,
		    verification_source = $7,
		    is_catch_all = ($4 = 'catch_all'),
		    verification_checked_at = NOW(),
		    verification_check_status = '',
		    -- A verdict a member set answers any re-check still waiting.
		    verification_requested_at = NULL,
		    updated_at = NOW()
		WHERE organization_id = $1 AND id = ANY($2)
	`
	params := []any{orgID, ids, w.Status, w.SubStatus, w.Reason, w.Provider, w.Source}
	cmd, err := resultDB(ctx, r.DB).Exec(ctx, query, params...)
	if err != nil {
		db.CaptureError(err, query, params, "exec")
		return 0, errx.InternalError()
	}
	return int(cmd.RowsAffected()), nil
}

// RequestContactsVerification queues a re-check of the org's listed contacts.
// The verdict is left in place, so campaigns keep routing on it until the
// new one lands.
func (r *contactRepository) RequestContactsVerification(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) (int, *errx.Error) {
	if len(ids) == 0 {
		return 0, nil
	}
	query := `
		UPDATE contacts
		SET verification_requested_at = NOW(),
		    updated_at = NOW()
		WHERE organization_id = $1 AND id = ANY($2)
	`
	params := []any{orgID, ids}
	cmd, err := resultDB(ctx, r.DB).Exec(ctx, query, params...)
	if err != nil {
		db.CaptureError(err, query, params, "exec")
		return 0, errx.InternalError()
	}
	return int(cmd.RowsAffected()), nil
}

// UndeliverableLeadIDs lists the campaign's leads the routing predicate skips
// for verification reasons (invalid, or risky with the risky toggle off).
func (r *contactRepository) UndeliverableLeadIDs(ctx context.Context, orgID, campaignID uuid.UUID) ([]uuid.UUID, *errx.Error) {
	query := `
		SELECT c.id
		FROM campaign_leads cl
		JOIN contacts c ON c.id = cl.contact_id
		JOIN campaigns cp ON cp.id = cl.campaign_id
		WHERE cl.campaign_id = $1 AND cp.organization_id = $2
		  AND (c.verification_status = 'invalid' OR (c.verification_status = 'risky' AND NOT cp.risky_emails))
	`
	params := []any{campaignID, orgID}
	rows, err := resultDB(ctx, r.DB).Query(ctx, query, params...)
	if err != nil {
		db.CaptureError(err, query, params, "query")
		return nil, errx.InternalError()
	}
	defer rows.Close()
	var out []uuid.UUID
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			db.CaptureError(err, "", nil, "UndeliverableLeadIDs scan")
			return nil, errx.InternalError()
		}
		out = append(out, id)
	}
	if err := rows.Err(); err != nil {
		db.CaptureError(err, "", nil, "UndeliverableLeadIDs rows")
		return nil, errx.InternalError()
	}
	return out, nil
}

// VerificationCounts is the org's contacts by verdict.
func (r *contactRepository) VerificationCounts(ctx context.Context, orgID uuid.UUID) (models.ContactVerificationCounts, *errx.Error) {
	var c models.ContactVerificationCounts
	query := `
		SELECT
			COUNT(*) FILTER (WHERE verification_status = 'valid'),
			COUNT(*) FILTER (WHERE verification_status = 'risky'),
			COUNT(*) FILTER (WHERE verification_status = 'invalid'),
			COUNT(*) FILTER (WHERE verification_status NOT IN ('valid','risky','invalid')),
			COUNT(*) FILTER (WHERE verification_checked_at IS NULL OR verification_requested_at IS NOT NULL)
		FROM contacts
		WHERE organization_id = $1
	`
	if err := resultDB(ctx, r.DB).QueryRow(ctx, query, orgID).Scan(&c.Valid, &c.Risky, &c.Invalid, &c.Unknown, &c.Pending); err != nil {
		db.CaptureError(err, query, []any{orgID}, "queryrow")
		return c, errx.InternalError()
	}
	return c, nil
}

// lookupContactColumns and scanLookupContact are the payload both sender lookups return.
const lookupContactColumns = `c.id, c.first_name, c.last_name, c.email, c.company, c.phone,
			c.custom_fields, c.subscribed, c.updated_at, c.created_at`

func (r *contactRepository) scanLookupContact(ctx context.Context, query string, args ...any) (*models.Contact, *errx.Error) {
	var contact models.Contact
	err := resultDB(ctx, r.DB).QueryRow(ctx, query, args...).Scan(
		&contact.ID, &contact.FirstName, &contact.LastName, &contact.Email,
		&contact.Company, &contact.Phone, &contact.CustomFields, &contact.Subscribed,
		&contact.UpdatedAt, &contact.CreatedAt,
	)
	if err != nil {
		if err == pgx.ErrNoRows {
			return nil, nil
		}
		db.CaptureError(err, query, args, "queryrow")
		return nil, errx.InternalError()
	}
	contact.Campaigns = []models.MiniCampaign{}
	contact.Categories = []models.MiniCategory{}
	attachContactSocial(ctx, resultDB(ctx, r.DB), nil, []*models.Contact{&contact})
	return &contact, nil
}

func (r *contactRepository) GetByEmailAndOrganization(ctx context.Context, organizationID uuid.UUID, email string) (*models.Contact, *errx.Error) {
	query := `
		SELECT ` + lookupContactColumns + `
		FROM contacts c
		WHERE c.organization_id = $1 AND c.email <> ''
		  AND LOWER(c.email) = LOWER($2)
		ORDER BY c.updated_at DESC
		LIMIT 1
	`
	return r.scanLookupContact(ctx, query, organizationID, strings.TrimSpace(email))
}

func (r *contactRepository) GetByThreadAndOrganization(ctx context.Context, organizationID uuid.UUID, thread models.ContactLookupThread) (*models.Contact, *errx.Error) {
	threadID := strings.TrimSpace(thread.ID)
	if threadID == "" {
		return nil, nil
	}
	allowed := thread.AllowedAccounts
	if allowed == nil {
		allowed = []uuid.UUID{}
	}
	// A Message-ID may name a send from any workspace mailbox; the Gmail thread handle only one holding the thread.
	query := `
		WITH msgs AS (
			SELECT ue.email_id, ue.message_id, ue.in_reply_to
			FROM unibox_emails ue
			JOIN email_accounts ea ON ea.id = ue.email_id
			WHERE ea.organization_id = $1 AND ue.thread_id = $2
			  AND ($3::uuid IS NULL OR ue.email_id = $3)
			  AND (cardinality($4::uuid[]) = 0 OR ue.email_id = ANY($4))
		),
		ids AS (
			SELECT DISTINCT x FROM (
				SELECT BTRIM(message_id, '<> ') AS x FROM msgs
				UNION ALL
				SELECT BTRIM(ref, '<> ') FROM msgs, unnest(COALESCE(msgs.in_reply_to, '{}')) AS ref
			) raw
			WHERE x <> ''
		),
		matched AS (
			SELECT t.id, 0 AS rank, t.created_at
			FROM tasks t
			WHERE t.task_type = 'campaign' AND t.message_id <> ''
			  AND t.message_id IN (SELECT x FROM ids UNION ALL SELECT '<' || x || '>' FROM ids)
			  AND t.email_account_id IN (SELECT id FROM email_accounts WHERE organization_id = $1)
			UNION ALL
			SELECT t.id, 1 AS rank, t.created_at
			FROM tasks t
			WHERE t.task_type = 'campaign' AND t.thread_id = $2
			  AND t.email_account_id IN (SELECT email_id FROM msgs)
		)
		SELECT ` + lookupContactColumns + `
		FROM matched m
		JOIN campaign_tasks ct ON ct.task_id = m.id
		JOIN contacts c ON c.id = ct.contact_id
		WHERE c.organization_id = $1
		ORDER BY m.rank, m.created_at DESC
		LIMIT 1
	`
	return r.scanLookupContact(ctx, query, organizationID, threadID, thread.AccountID, allowed)
}

func (r *contactRepository) OwnerUserID(ctx context.Context, organizationID, contactID uuid.UUID) (*uuid.UUID, error) {
	var userID uuid.UUID
	err := resultDB(ctx, r.DB).QueryRow(ctx,
		`SELECT user_id FROM contacts WHERE id = $1 AND organization_id = $2`,
		contactID, organizationID,
	).Scan(&userID)
	if err != nil {
		if err == pgx.ErrNoRows {
			return nil, nil
		}
		return nil, err
	}
	return &userID, nil
}

func (r *contactRepository) GetByIDsAndOrganization(ctx context.Context, organizationID uuid.UUID, ids []uuid.UUID) ([]models.Contact, *errx.Error) {
	if len(ids) == 0 {
		return []models.Contact{}, nil
	}
	query := `
		SELECT
			c.id, c.first_name, c.last_name, c.email, c.company, c.phone,
			c.custom_fields, c.subscribed, c.updated_at, c.created_at
		FROM contacts c
		WHERE c.organization_id = $1 AND c.id = ANY($2)
	`
	rows, err := resultDB(ctx, r.DB).Query(ctx, query, organizationID, ids)
	if err != nil {
		db.CaptureError(err, query, []any{organizationID, ids}, "query")
		return nil, errx.InternalError()
	}
	defer rows.Close()

	out := make([]models.Contact, 0, len(ids))
	for rows.Next() {
		var c models.Contact
		if err := rows.Scan(
			&c.ID, &c.FirstName, &c.LastName, &c.Email,
			&c.Company, &c.Phone, &c.CustomFields, &c.Subscribed,
			&c.UpdatedAt, &c.CreatedAt,
		); err != nil {
			db.CaptureError(err, "", nil, "GetByIDsAndOrganization scan")
			return nil, errx.InternalError()
		}
		c.Campaigns = []models.MiniCampaign{}
		c.Categories = []models.MiniCategory{}
		out = append(out, c)
	}
	if err := rows.Err(); err != nil {
		db.CaptureError(err, "", nil, "GetByIDsAndOrganization rows")
		return nil, errx.InternalError()
	}
	rows.Close()
	attachContactSocialSlice(ctx, resultDB(ctx, r.DB), &organizationID, out)
	return out, nil
}

// contactSortKind decides three things that have to agree: how a row's sort
// value is written into the cursor, how the cursor's text is cast back for the
// comparison, and what counts as a well-formed boundary.
type contactSortKind int

const (
	sortText contactSortKind = iota
	sortTimestamp
	sortNumber
)

// contactSortTimeLayout mirrors the to_char pattern below, so Go validates
// exactly the boundaries Postgres will accept.
const contactSortTimeLayout = "2006-01-02 15:04:05.000000"

// contactSort describes one sortable column of the contacts list: the SQL to
// order and compare on, its kind, and whether the column admits NULL (which
// decides where the NULL block sits in the order). Every column here is
// currently NOT NULL; flipping `nullable` turns on the NULL-aware keyset
// branches so a nullable sort cannot silently truncate the list.
type contactSort struct {
	expr     string
	kind     contactSortKind
	nullable bool
}

// render is the SELECT expression that puts a row's sort value in the cursor.
// Timestamps get an explicit pattern rather than ::text so a token does not
// depend on the server's DateStyle.
func (s contactSort) render() string {
	if s.kind == sortTimestamp {
		return fmt.Sprintf("to_char(%s, 'YYYY-MM-DD HH24:MI:SS.US')", s.expr)
	}
	return "(" + s.expr + ")::text"
}

// bound casts a cursor's text boundary back to what expr compares in.
func (s contactSort) bound(placeholder string) string {
	switch s.kind {
	case sortTimestamp:
		return placeholder + "::text::timestamp"
	case sortNumber:
		return placeholder + "::text::bigint"
	default:
		return placeholder + "::text"
	}
}

// wellFormed rejects a boundary the cast would choke on, so a hand-made cursor
// is a 400 instead of a database error surfacing as a 500.
func (s contactSort) wellFormed(v string) bool {
	switch s.kind {
	case sortTimestamp:
		_, err := time.Parse(contactSortTimeLayout, v)
		return err == nil
	case sortNumber:
		_, err := strconv.ParseInt(v, 10, 64)
		return err == nil
	default:
		return true
	}
}

// campaignCountLateral counts one contact's campaign memberships, joined only
// when a filter or the sort actually needs it.
const campaignCountLateral = `LEFT JOIN LATERAL (
			SELECT COUNT(*) AS campaign_count
			FROM campaign_leads cl1
			WHERE cl1.contact_id = c.id
		) cl ON TRUE`

var contactSorts = map[string]contactSort{
	"first_name":     {expr: "c.first_name", kind: sortText},
	"last_name":      {expr: "c.last_name", kind: sortText},
	"email":          {expr: "c.email", kind: sortText},
	"company":        {expr: "c.company", kind: sortText},
	"phone":          {expr: "c.phone", kind: sortText},
	"created_at":     {expr: "c.created_at", kind: sortTimestamp},
	"updated_at":     {expr: "c.updated_at", kind: sortTimestamp},
	"campaign_count": {expr: "COALESCE(cl.campaign_count,0)", kind: sortNumber},
	// Contacts the provider sweep has not reached sort after every known host.
	"mail_host": {expr: "NULLIF(c.mail_host, '')", kind: sortText, nullable: true},
}

// resolveContactSort turns a request's sort_by into the column the list orders
// on. Search and SearchIDs both go through it, so "select all matching" walks
// the rows in the order the list showed them.
//
// A custom field ("custom:<key>") sorts on its jsonb value as text, with a
// blank value treated as missing so it sits with the rows that lack the field.
// The key is a bound parameter, never written into the SQL: it is user data.
// The placeholder is appended to args here, so the same expression serves the
// cursor comparison, the sort_value column and ORDER BY. Anything unknown
// falls back to created_at, the documented behaviour.
func resolveContactSort(sortBy string, args *[]any, argIndex *int) (string, contactSort) {
	if spec, ok := contactSorts[sortBy]; ok {
		return sortBy, spec
	}
	if key, ok := models.ContactSortCustomField(sortBy); ok && utils.IsValidJSONKey(key) {
		spec := contactSort{
			expr:     fmt.Sprintf("NULLIF(c.custom_fields ->> $%d::text, '')", *argIndex),
			kind:     sortText,
			nullable: true,
		}
		*args = append(*args, key)
		*argIndex++
		return models.ContactSortCustomPrefix + key, spec
	}
	return "created_at", contactSorts["created_at"]
}

// contactFilter is a compiled contact search: the WHERE terms, the args they
// bind, the next free placeholder, and (single-campaign Leads view only) the
// placeholder the lead-progress subquery reuses.
type contactFilter struct {
	clauses        []string
	args           []any
	nextArg        int
	singleCampaign string
}

// contactSearchMaxTerms bounds how many words one search box turns into ILIKE
// terms; past a handful the extra scans cost more than they narrow.
const contactSearchMaxTerms = 6

// contactSearchTerms splits a contact search into the words that must each
// match some field. An empty or whitespace-only query yields no terms, which
// leaves the search unfiltered exactly as before.
func contactSearchTerms(query string) []string {
	terms := strings.Fields(query)
	if len(terms) > contactSearchMaxTerms {
		terms = terms[:contactSearchMaxTerms]
	}
	return terms
}

// buildContactFilter compiles a search request into WHERE terms. Search and
// SearchIDs share it so a "select all" bulk action resolves exactly the rows
// the list was showing, filter for filter.
func (r *contactRepository) buildContactFilter(ctx context.Context, orgID string, filters models.SearchContacts) (*contactFilter, *errx.Error) {
	var whereClauses []string
	var args []any
	argIndex := 1

	// -----------------------------
	// Base filter: user_id
	// -----------------------------
	whereClauses = append(whereClauses, fmt.Sprintf("c.organization_id = $%d", argIndex))
	args = append(args, orgID)
	argIndex++

	// -----------------------------
	// Text search across core fields
	// -----------------------------
	// Every word of the query has to match one of the fields, rather than the
	// query as a whole matching one of them: no single column holds both
	// halves of a person's name, so "Test Demo" found nothing while "Test"
	// found the contact (issue #413).
	for _, term := range contactSearchTerms(filters.Query) {
		whereClauses = append(whereClauses, fmt.Sprintf(`
			(c.first_name ILIKE $%d OR
			 c.last_name ILIKE $%d OR
			 c.email ILIKE $%d OR
			 c.company ILIKE $%d OR
			 c.phone ILIKE $%d)
		`, argIndex, argIndex, argIndex, argIndex, argIndex))
		args = append(args, "%"+term+"%")
		argIndex++
	}

	// -----------------------------
	// Custom field filters (JSONB)
	// -----------------------------
	for _, f := range filters.CustomFieldFilters {
		name := utils.NormalizeJSONKey(f.Name)
		if name == "" || f.Value == "" || !utils.IsValidJSONKey(name) {
			continue
		}
		field := fmt.Sprintf("c.custom_fields ->> $%d::text", argIndex)
		var op, val string
		switch f.Type {
		case models.SearchContactsFilterTypeEqual:
			op, val = "=", f.Value
		case models.SearchContactsFilterTypeNotEqual:
			// A contact without the field is not equal to the value either.
			field = "COALESCE(" + field + ", '')"
			op, val = "<>", f.Value
		case models.SearchContactsFilterTypeStartsWith:
			op, val = "ILIKE", escapeLike(f.Value)+"%"
		case models.SearchContactsFilterTypeEndsWith:
			op, val = "ILIKE", "%"+escapeLike(f.Value)
		case models.SearchContactsFilterTypeNotContains:
			field = "COALESCE(" + field + ", '')"
			op, val = "NOT ILIKE", "%"+escapeLike(f.Value)+"%"
		default:
			op, val = "ILIKE", "%"+escapeLike(f.Value)+"%"
		}
		// The key is a bound parameter, never interpolated: custom-field
		// names are user data and now legitimately contain spaces.
		whereClauses = append(whereClauses, fmt.Sprintf(`%s %s $%d`, field, op, argIndex+1))
		args = append(args, name, val)
		argIndex += 2
	}

	// -----------------------------
	// Subscription filter
	// -----------------------------
	if filters.Subscribed != nil {
		whereClauses = append(whereClauses, fmt.Sprintf("c.subscribed = $%d", argIndex))
		args = append(args, *filters.Subscribed)
		argIndex++
	}
	if filters.VerificationStatus != "" {
		whereClauses = append(whereClauses, fmt.Sprintf("c.verification_status = $%d", argIndex))
		args = append(args, filters.VerificationStatus)
		argIndex++
	}
	if len(filters.MailHosts) > 0 {
		whereClauses = append(whereClauses, fmt.Sprintf("c.mail_host = ANY($%d)", argIndex))
		args = append(args, filters.MailHosts)
		argIndex++
	}

	// -----------------------------
	// Date filters
	// -----------------------------
	if filters.CreatedAfter != nil {
		whereClauses = append(whereClauses, fmt.Sprintf("c.created_at > $%d", argIndex))
		args = append(args, *filters.CreatedAfter)
		argIndex++
	}
	if filters.CreatedBefore != nil {
		whereClauses = append(whereClauses, fmt.Sprintf("c.created_at < $%d", argIndex))
		args = append(args, *filters.CreatedBefore)
		argIndex++
	}
	if filters.UpdatedAfter != nil {
		whereClauses = append(whereClauses, fmt.Sprintf("c.updated_at > $%d", argIndex))
		args = append(args, *filters.UpdatedAfter)
		argIndex++
	}
	if filters.UpdatedBefore != nil {
		whereClauses = append(whereClauses, fmt.Sprintf("c.updated_at < $%d", argIndex))
		args = append(args, *filters.UpdatedBefore)
		argIndex++
	}

	// -----------------------------
	// Campaign IDs filter (must be in ALL specified campaigns)
	// -----------------------------
	// When filtering by exactly one campaign (the campaign Leads view), we also
	// surface each contact's per-campaign processing state. Capture that single
	// campaign's bound placeholder so the progress subquery can reuse it without
	// appending another arg.
	singleCampaignPlaceholder := ""
	if len(filters.CampaignIDs) > 0 {
		placeholders := make([]string, len(filters.CampaignIDs))
		for i, id := range filters.CampaignIDs {
			placeholders[i] = fmt.Sprintf("$%d", argIndex)
			args = append(args, id)
			argIndex++
		}
		if len(filters.CampaignIDs) == 1 {
			singleCampaignPlaceholder = placeholders[0]
		}
		// One EXISTS per campaign ("in ALL of them"), each a primary-key probe
		// the planner can run either way round: driving from the ordered
		// contacts index for a broad campaign, or from the leads for a narrow
		// one. A GROUP BY/HAVING over campaign_leads forces the second.
		for _, ph := range placeholders {
			whereClauses = append(whereClauses, fmt.Sprintf(
				"EXISTS (SELECT 1 FROM campaign_leads cle WHERE cle.campaign_id = %s AND cle.contact_id = c.id)", ph))
		}
	}

	// -----------------------------
	// Lead status filter (single-campaign Leads view only)
	// -----------------------------
	// The derived status has no stored column, so reproduce the same priority
	// chain used on read (unsubscribed > bounced > replied > failed >
	// processing > queued) as a boolean predicate over the campaign's progress
	// rows. Only
	// meaningful with exactly one campaign bound; ignored otherwise.
	if filters.LeadStatus != "" && singleCampaignPlaceholder != "" {
		if clause := leadStatusClause(filters.LeadStatus, singleCampaignPlaceholder); clause != "" {
			whereClauses = append(whereClauses, clause)
		}
	}
	// Engagement composes with lead_status as AND, so "replied AND not_opened"
	// is a valid (if odd) combination rather than one overriding the other.
	if filters.Engagement != "" && singleCampaignPlaceholder != "" {
		if clause := leadEngagementClause(filters.Engagement, singleCampaignPlaceholder); clause != "" {
			whereClauses = append(whereClauses, clause)
		}
	}

	// -----------------------------
	// Category IDs filter (must have ALL specified categories)
	// -----------------------------
	if len(filters.CategoryIDs) > 0 {
		placeholders := make([]string, len(filters.CategoryIDs))
		for i, id := range filters.CategoryIDs {
			placeholders[i] = fmt.Sprintf("$%d", argIndex)
			args = append(args, id)
			argIndex++
		}
		for _, ph := range placeholders {
			whereClauses = append(whereClauses, fmt.Sprintf(
				"EXISTS (SELECT 1 FROM contact_categories cce WHERE cce.category_id = %s AND cce.contact_id = c.id)", ph))
		}
	}

	// -----------------------------
	// Segment membership (must be in ALL specified segments)
	// -----------------------------
	// Each segment compiles to its own predicate; args grow in lockstep with
	// argIndex, which the builder relies on.
	for _, raw := range filters.SegmentIDs {
		sid, err := uuid.Parse(raw)
		if err != nil {
			return nil, errx.New(errx.BadRequest, "invalid segment id")
		}
		orgUUID, err := uuid.Parse(orgID)
		if err != nil {
			return nil, errx.New(errx.BadRequest, "invalid organization id")
		}
		clause, nextArgs, cerr := compileSavedSegment(ctx, r.DB, orgUUID, sid, args)
		if cerr != nil {
			db.CaptureError(cerr, "segment compile", nil, "query")
			return nil, errx.InternalError()
		}
		args = nextArgs
		argIndex = len(args) + 1
		whereClauses = append(whereClauses, "("+clause+")")
	}

	// -----------------------------
	// Campaign count filters (min/max)
	// -----------------------------
	if filters.MinCampaigns != nil {
		whereClauses = append(whereClauses, fmt.Sprintf("COALESCE(cl.campaign_count,0) >= $%d", argIndex))
		args = append(args, *filters.MinCampaigns)
		argIndex++
	}
	if filters.MaxCampaigns != nil {
		whereClauses = append(whereClauses, fmt.Sprintf("COALESCE(cl.campaign_count,0) <= $%d", argIndex))
		args = append(args, *filters.MaxCampaigns)
		argIndex++
	}

	return &contactFilter{
		clauses:        whereClauses,
		args:           args,
		nextArg:        argIndex,
		singleCampaign: singleCampaignPlaceholder,
	}, nil
}

// leadRowJSON is the campaign_leads half of a Leads-list row: the fields read
// together because they come from one lead row.
type leadRowJSON struct {
	ExternalReply *models.ExternalReply   `json:"external_reply"`
	Sender        *string                 `json:"sender"`
	CC            []models.CampaignLeadCC `json:"cc"`
	Hold          *models.LeadHold        `json:"hold"`
}

// contactOutreachSelect is a search row's engagement across every campaign,
// the same counts and times the contact 360 reports. One indexed aggregate per
// returned row, so it costs a page, not the organization.
var contactOutreachSelect = `(
	SELECT json_build_object(
		'sent',    COUNT(*) FILTER (WHERE a.sent_at IS NOT NULL AND ` + progressIsEmailStep("a") + `),
		'opened',  COUNT(*) FILTER (WHERE a.opened_at IS NOT NULL AND NOT a.opened_machine),
		'clicked', COUNT(*) FILTER (WHERE a.clicked_at IS NOT NULL),
		'replied', COUNT(*) FILTER (WHERE a.replied_at IS NOT NULL),
		'bounced', COUNT(*) FILTER (WHERE a.bounced_at IS NOT NULL),
		'last_sent_at',    MAX(a.sent_at) FILTER (WHERE ` + progressIsEmailStep("a") + `),
		'last_opened_at',  MAX(a.opened_at) FILTER (WHERE NOT a.opened_machine),
		'last_clicked_at', MAX(a.clicked_at),
		'last_replied_at', MAX(a.replied_at),
		'last_bounced_at', MAX(a.bounced_at)
	)
	FROM campaign_contact_progress a
	WHERE a.contact_id = c.id
)`

func (r *contactRepository) Search(
	ctx context.Context,
	orgID string,
	category *string,
	cursor *paging.SortCursor,
	filters models.SearchContacts,
	limit int32,
) (*models.ContactsResult, *errx.Error) {
	fq, ferr := r.buildContactFilter(ctx, orgID, filters)
	if ferr != nil {
		return nil, ferr
	}
	whereClauses := fq.clauses
	args := fq.args
	argIndex := fq.nextArg
	singleCampaignPlaceholder := fq.singleCampaign

	// -----------------------------
	// Sort logic
	// -----------------------------
	// campaign_count is a computed column, so the cursor compares against the
	// expression rather than the SELECT alias, which WHERE cannot see.
	sortName, spec := resolveContactSort(filters.SortBy, &args, &argIndex)
	direction := "DESC"
	nulls := "NULLS FIRST"
	if filters.Reverse {
		direction = "ASC"
		nulls = "NULLS LAST"
	}
	sortBy := spec.expr
	// The ordering the cursor is taken under. A token minted under a different
	// one points at a position that does not exist here.
	sortKey := sortName + ":" + strings.ToLower(direction)

	// -----------------------------
	// Cursor pagination
	// -----------------------------
	// Keyset, not offset: the token carries the boundary row's own sort value
	// alongside its id, so a row deleted or re-sorted between pages cannot move
	// the boundary.
	if cursor != nil {
		if cursor.Sort != sortKey {
			return nil, errx.New(errx.BadRequest, "invalid cursor")
		}
		if cursor.Value == nil && !spec.nullable {
			return nil, errx.New(errx.BadRequest, "invalid cursor")
		}
		if cursor.Value != nil && !spec.wellFormed(*cursor.Value) {
			return nil, errx.New(errx.BadRequest, "invalid cursor")
		}
		// The tiebreak follows the sort direction, so one index serves both ways
		// round; the boundary row itself is included because it is this page's
		// first row.
		cmp, tie := "<", "<="
		if direction == "ASC" {
			cmp, tie = ">", ">="
		}
		var after string
		if spec.nullable && cursor.Value == nil {
			// The boundary sits in the NULL block: the rest of that block by
			// id, plus every non-NULL row when NULLs come first. No value is
			// bound here, because a parameter the clause never names is one
			// Postgres cannot type.
			idArg := fmt.Sprintf("$%d", argIndex)
			args = append(args, cursor.ID)
			argIndex++
			after = fmt.Sprintf("(%s IS NULL AND c.id %s %s)", sortBy, tie, idArg)
			if nulls == "NULLS FIRST" {
				after += fmt.Sprintf(" OR %s IS NOT NULL", sortBy)
			}
		} else {
			bound := spec.bound(fmt.Sprintf("$%d", argIndex))
			args = append(args, cursor.Value)
			argIndex++
			idArg := fmt.Sprintf("$%d", argIndex)
			args = append(args, cursor.ID)
			argIndex++
			after = fmt.Sprintf("(%[1]s %[2]s %[3]s OR (%[1]s = %[3]s AND c.id %[5]s %[4]s))", sortBy, cmp, bound, idArg, tie)
			if spec.nullable && nulls == "NULLS LAST" {
				// Past the non-NULL rows, the NULL block still follows.
				after += fmt.Sprintf(" OR %s IS NULL", sortBy)
			}
		}
		whereClauses = append(whereClauses, "("+after+")")
	}

	// -----------------------------
	// Build WHERE SQL
	// -----------------------------
	whereSQL := ""
	if len(whereClauses) > 0 {
		whereSQL = "WHERE " + strings.Join(whereClauses, " AND ")
	}

	// Per-campaign lead progress. Only computed in the single-campaign (Leads
	// view) case; otherwise the column is NULL so the scan list stays fixed.
	// `last_at` is the latest of any touchpoint timestamp (GREATEST skips NULLs);
	// counts aggregate across every step the contact was sent in this campaign.
	leadProgressSelect := "NULL::json"
	if singleCampaignPlaceholder != "" {
		leadProgressSelect = fmt.Sprintf(`(
			SELECT json_build_object(
				'sent',    COUNT(*) FILTER (WHERE p.sent_at IS NOT NULL AND `+progressIsEmailStep("p")+`),
				-- Human opens only; automated fetches (Apple MPP prefetch, UA-less
				-- clients) are counted apart so they never read as engagement.
				'opened',  COUNT(*) FILTER (WHERE p.opened_at IS NOT NULL AND NOT p.opened_machine),
				'machine_opened', COUNT(*) FILTER (WHERE p.opened_at IS NOT NULL AND p.opened_machine),
				'clicked', COUNT(*) FILTER (WHERE p.clicked_at IS NOT NULL),
				'replied', COUNT(*) FILTER (WHERE p.replied_at IS NOT NULL),
				'bounced', COUNT(*) FILTER (WHERE p.bounced_at IS NOT NULL),
				-- Steps the mailbox could not send after every retry.
				'failed',  COUNT(*) FILTER (WHERE p.sent_at IS NULL AND p.failed_at IS NOT NULL AND p.send_attempts >= %[2]d),
				'failure_reason', (
					SELECT fp.failure_reason FROM campaign_contact_progress fp
					WHERE fp.campaign_id = %[1]s AND fp.contact_id = c.id AND fp.failed_at IS NOT NULL
					ORDER BY fp.failed_at DESC LIMIT 1
				),
				'last_at', MAX(GREATEST(p.sent_at, p.opened_at, p.clicked_at, p.replied_at, p.bounced_at, p.failed_at)),
				-- Routing will never send to this lead: its address failed
				-- verification. Surfaced so it reads "undeliverable" instead of
				-- sitting at "pending" forever with no explanation.
				'undeliverable', %[3]s,
				'skipped', %[7]s,
				-- Total email steps in the sequence, to tell "still sending" (active)
				-- apart from "every step sent" (completed/done).
				'total_steps', (SELECT COUNT(*) FROM sequences st WHERE st.campaign_id = %[1]s AND st.kind = 'email'),
				-- The lead row: the mailbox its whole sequence sends from
				-- (fixed when the first email went out, null until then), and
				-- the live hold — an out-of-office auto-reply parking the
				-- contact until they are back, or a member pausing them by
				-- hand. Read live, so a dated hold stops counting the moment it
				-- expires without anything having to write.
				--
				-- One subquery for both: they resolve the same primary-key row,
				-- and this runs once per row of the Leads list.
				'lead', (
					SELECT json_build_object(
						'sender', (SELECT ea.email FROM email_accounts ea WHERE ea.id = hl.email_account_id),
						-- Contacts copied on every email to this lead.
						'cc', %[5]s,
						'hold', %[4]s, 'external_reply', %[6]s
					)
					FROM campaign_leads hl
					WHERE hl.campaign_id = %[1]s AND hl.contact_id = c.id
				),
				-- The step the contact is on now = the latest step actually sent.
				-- Labelled the same way the canvas does: custom name, else
				-- "Email N" (Nth email-kind step by position), else action label.
				'step', (
					SELECT CASE
						WHEN NULLIF(BTRIM(s.name), '') IS NOT NULL THEN s.name
						WHEN s.kind = 'email' THEN 'Email ' || (
							SELECT COUNT(*) FROM sequences s2
							WHERE s2.campaign_id = s.campaign_id AND s2.kind = 'email'
							  AND (s2.position < s.position
							       OR (s2.position = s.position AND s2.created_at <= s.created_at))
						)::text
						WHEN s.kind = 'action' THEN (CASE s.action->>'type'
							WHEN 'add_tag'     THEN 'Add tag'
							WHEN 'remove_tag'  THEN 'Remove tag'
							WHEN 'add_to_segment' THEN 'Add to segment'
							WHEN 'remove_from_segment' THEN 'Remove from segment'
							WHEN 'unsubscribe' THEN 'Unsubscribe'
							WHEN 'notify'      THEN 'Notify'
							ELSE 'Action' END)
						ELSE 'Step'
					END
					FROM campaign_contact_progress lp
					JOIN sequences s ON s.id = lp.sequence_id
					WHERE lp.campaign_id = %[1]s AND lp.contact_id = c.id AND lp.sent_at IS NOT NULL
					ORDER BY lp.sent_at DESC
					LIMIT 1
				)
			)
			FROM campaign_contact_progress p
			WHERE p.campaign_id = %[1]s AND p.contact_id = c.id
		)`, singleCampaignPlaceholder, config.CampaignSendMaxAttempts, undeliverableClause(singleCampaignPlaceholder), effectiveLeadHoldJSON("hl"), leadCCJSONSQL(singleCampaignPlaceholder), externalReplyJSON("hl"), providerSkippedClause(singleCampaignPlaceholder))
	}

	// campaign_count is only ever read by the min/max filters and the
	// campaign_count sort; the response carries the campaign list itself. So the
	// count is a lateral computed for the rows that survive, and it is left out
	// entirely when nothing asks for it. Aggregating the whole campaign_leads
	// table on every search was the list's dominant cost.
	campaignCountJoin := ""
	if filters.MinCampaigns != nil || filters.MaxCampaigns != nil || sortName == "campaign_count" {
		campaignCountJoin = campaignCountLateral
	}

	// Main query.
	//
	// Both the `campaigns` and `categories` agg subqueries scope on the
	// organization so they can't leak rows from another workspace that happens
	// to share a contact id (theoretically impossible thanks to the outer
	// WHERE, but cheap defence-in-depth). They reuse the same $%d placeholder
	// so the org id is appended once. The categories one compared that id
	// against categories.user_id until #436, which matched nothing, so every
	// row in the contact list came back with no categories at all.
	query := fmt.Sprintf(`
		SELECT
			c.id, c.first_name, c.last_name, c.email, c.company, c.phone,
			c.custom_fields, c.subscribed, c.updated_at, c.created_at,
			c.verification_status, c.verification_reason, c.is_catch_all, c.verification_checked_at,
			c.verification_source, c.verification_provider, c.verification_sub_status, c.verification_confidence,
			c.verification_requested_at, c.mail_host, c.esp_provider,
			COALESCE(
				(
					SELECT json_agg(json_build_object('id', cam.id, 'name', cam.name))
					FROM campaign_leads cl2
					JOIN campaigns cam ON cl2.campaign_id = cam.id
					WHERE cl2.contact_id = c.id
					AND cam.organization_id = $%d
				), '[]'::json
			) AS campaigns,
			COALESCE(
				(
					SELECT json_agg(json_build_object('id', cat.id, 'title', cat.title, 'color', cat.color) ORDER BY cat.position ASC, cat.title ASC)
					FROM contact_categories cc
					JOIN categories cat ON cc.category_id = cat.id
					WHERE cc.contact_id = c.id
					AND cat.organization_id = $%d
				), '[]'::json
			) AS categories,
			%s AS lead_progress,
			`+contactOutreachSelect+` AS outreach,
			%s AS sort_value
		FROM contacts c
		%s
		%s
		ORDER BY %s %s %s, c.id %s
		LIMIT $%d
	`, argIndex, argIndex, leadProgressSelect, spec.render(), campaignCountJoin, whereSQL, sortBy, direction, nulls, direction, argIndex+1)

	args = append(args, orgID, limit+1)

	// Skip total count if cursor exists
	var totalCount *int64
	if cursor == nil {
		countJoin := ""
		if filters.MinCampaigns != nil || filters.MaxCampaigns != nil {
			countJoin = campaignCountLateral
		}
		countQuery := fmt.Sprintf(`
			SELECT COUNT(*)
			FROM contacts c
			%s
			%s
		`, countJoin, whereSQL)
		// The count sees the filter terms only: no cursor on a first page, and
		// the sort's own parameter (a custom field's key) is not referenced by
		// the WHERE, so passing it would leave Postgres a placeholder it cannot
		// type.
		var tmp int64
		if err := resultDB(ctx, r.DB).QueryRow(ctx, countQuery, fq.args...).Scan(&tmp); err != nil {
			db.CaptureError(err, "countQuery", args, "queryrow")
			return nil, errx.InternalError()
		}
		totalCount = &tmp
	}

	// -----------------------------
	// Execute query
	// -----------------------------
	rows, err := resultDB(ctx, r.DB).Query(ctx, query, args...)
	if err != nil {
		db.CaptureError(err, query, args, "query")
		return nil, errx.InternalError()
	}
	defer rows.Close()

	// Initialize as non-nil so JSON marshals to [] on zero rows. A nil
	// slice marshals to `null`, and the frontend's flatMap((p) => p.data)
	// then produces [null], which crashes any downstream `.subscribed`
	// access. Always return an array.
	contacts := make([]models.Contact, 0, limit+1)
	// The sort value of each row, kept alongside so the next cursor carries the
	// boundary instead of re-reading it from a row that may be gone by then.
	sortValues := make([]*string, 0, limit+1)
	for rows.Next() {
		var c models.Contact
		var campaignsJSON []byte
		var categoriesJSON []byte
		var leadProgressJSON []byte
		var outreachJSON []byte
		var sortValue *string

		if err := rows.Scan(
			&c.ID, &c.FirstName, &c.LastName, &c.Email,
			&c.Company, &c.Phone, &c.CustomFields, &c.Subscribed,
			&c.UpdatedAt, &c.CreatedAt,
			&c.VerificationStatus, &c.VerificationReason, &c.IsCatchAll, &c.VerificationCheckedAt,
			&c.VerificationSource, &c.VerificationProvider, &c.VerificationSubStatus, &c.VerificationConfidence,
			&c.VerificationRequestedAt, &c.MailHost, &c.ESPProvider,
			&campaignsJSON, &categoriesJSON, &leadProgressJSON, &outreachJSON,
			&sortValue,
		); err != nil {
			db.CaptureError(err, "", nil, "scan")
			return nil, errx.InternalError()
		}
		// Per-campaign lead progress (single-campaign Leads view only). Derive
		// the single display status from the counts + subscription flag.
		if len(leadProgressJSON) > 0 {
			var lp struct {
				Sent       int        `json:"sent"`
				Opened     int        `json:"opened"`
				MachineOpn int        `json:"machine_opened"`
				Clicked    int        `json:"clicked"`
				Replied    int        `json:"replied"`
				Bounced    int        `json:"bounced"`
				Failed     int        `json:"failed"`
				FailReason *string    `json:"failure_reason"`
				TotalSteps int        `json:"total_steps"`
				LastAt     *time.Time `json:"last_at"`
				Step       *string    `json:"step"`
				// The lead row's own fields, read together because they come
				// from one campaign_leads row.
				Lead *leadRowJSON `json:"lead"`

				Undeliverable bool `json:"undeliverable"`
				Skipped       bool `json:"skipped"`
			}
			if err := json.Unmarshal(leadProgressJSON, &lp); err != nil {
				errs.CaptureException(err)
				return nil, errx.InternalError()
			}
			// Absent only when the contact is not a lead of the campaign,
			// which the outer query already excludes.
			lead := lp.Lead
			if lead == nil {
				lead = &leadRowJSON{}
			}
			status := models.LeadStatusPending
			switch {
			case !c.Subscribed:
				status = models.LeadStatusUnsubscribed
			case lp.Bounced > 0:
				status = models.LeadStatusBounced
			case lp.Replied > 0:
				status = models.LeadStatusReplied
			case lp.Failed > 0:
				status = models.LeadStatusFailed
			case lead.Hold != nil && lead.Hold.Source == "send_recovery":
				status = models.LeadStatusPaused
			case lp.Sent > 0 && lp.TotalSteps > 0 && lp.Sent >= lp.TotalSteps:
				// Every email step has been sent and the contact hasn't replied
				// or bounced: the sequence is exhausted, so the lead is done.
				status = models.LeadStatusCompleted
			case lead.Hold != nil:
				// Parked mid-sequence: an out-of-office auto-reply or a
				// member's own pause. The lead keeps its place and resumes.
				status = models.LeadStatusPaused
			case lp.Skipped:
				status = models.LeadStatusSkipped
			case lp.Sent > 0:
				status = models.LeadStatusActive
			case lp.Undeliverable:
				// Nothing sent and nothing ever will be: verification refused
				// the address, so routing skips it.
				status = models.LeadStatusUndeliverable
			}
			currentStep := ""
			if lp.Step != nil {
				currentStep = *lp.Step
			}
			failureReason := ""
			if status == models.LeadStatusFailed && lp.FailReason != nil {
				failureReason = *lp.FailReason
			}
			sender := ""
			if lead.Sender != nil {
				sender = *lead.Sender
			}
			if reply := lead.ExternalReply; reply != nil && (lp.LastAt == nil || reply.RecordedAt.After(*lp.LastAt)) {
				lp.LastAt = &reply.RecordedAt
			}
			c.CampaignLead = &models.ContactCampaignProgress{
				Status:         status,
				Hold:           lead.Hold,
				ExternalReply:  lead.ExternalReply,
				CC:             lead.CC,
				Sender:         sender,
				Sent:           lp.Sent,
				Opened:         lp.Opened,
				MachineOpened:  lp.MachineOpn,
				Clicked:        lp.Clicked,
				Replied:        lp.Replied,
				Bounced:        lp.Bounced,
				LastActivityAt: lp.LastAt,
				CurrentStep:    currentStep,
				FailureReason:  failureReason,
			}
		}

		c.Outreach = &models.ContactOutreach{}
		if len(outreachJSON) > 0 {
			if err := json.Unmarshal(outreachJSON, c.Outreach); err != nil {
				errs.CaptureException(err)
				return nil, errx.InternalError()
			}
		}

		if len(campaignsJSON) > 0 {
			var campaigns []struct {
				ID   string `json:"id"`
				Name string `json:"name"`
			}
			if err := json.Unmarshal(campaignsJSON, &campaigns); err != nil {
				errs.CaptureException(err)
				return nil, errx.InternalError()
			}
			c.Campaigns = make([]models.MiniCampaign, len(campaigns))
			for i, cm := range campaigns {
				c.Campaigns[i] = models.MiniCampaign{ID: cm.ID, Name: cm.Name}
			}
		} else {
			c.Campaigns = []models.MiniCampaign{}
		}

		if len(categoriesJSON) > 0 {
			if err := json.Unmarshal(categoriesJSON, &c.Categories); err != nil {
				errs.CaptureException(err)
				return nil, errx.InternalError()
			}
		}
		if c.Categories == nil {
			c.Categories = []models.MiniCategory{}
		}

		contacts = append(contacts, c)
		sortValues = append(sortValues, sortValue)
	}

	// Next cursor. The (limit+1)-th row is the first row of the NEXT page, so
	// its position is the boundary and the id comparison is inclusive.
	var nextCursor *string
	var hasMore bool
	if len(contacts) > int(limit) {
		hasMore = true
		nextCursor = paging.EncodeSort(sortKey, sortValues[limit], contacts[limit].ID)
		contacts = contacts[:limit]
	}
	rows.Close()
	if oid, err := uuid.Parse(orgID); err == nil {
		attachContactSocialSlice(ctx, resultDB(ctx, r.DB), &oid, contacts)
	}

	return &models.ContactsResult{
		Data: contacts,
		Pagination: models.Pagination{
			Total:      totalCount,
			NextCursor: nextCursor,
			HasMore:    hasMore,
		},
	}, nil
}

// SearchCounts returns org-wide contact facet totals for the browse sidebar.
// Two small aggregates: the scalar facets over contacts (subscription +
// campaign membership derived from the campaign_leads count), and per-category
// contact counts joined through the org's contacts. Independent of any search
// filter, like the campaigns-overview drawer counts.
// SearchIDs resolves a search request to the matching contact ids. It shares
// buildContactFilter with Search, so the set is exactly the one the list
// showed; ordering follows the same sort so a capped result is the first max
// rows the user was looking at rather than an arbitrary slice.
func (r *contactRepository) SearchIDs(ctx context.Context, orgID string, filters models.SearchContacts, max int) ([]uuid.UUID, *errx.Error) {
	if _, err := uuid.Parse(orgID); err != nil {
		return nil, errx.ErrUuid
	}
	if max <= 0 {
		max = models.MaxContactBulkSelection
	}

	fq, ferr := r.buildContactFilter(ctx, orgID, filters)
	if ferr != nil {
		return nil, ferr
	}
	args := fq.args
	argIndex := fq.nextArg

	sortName, spec := resolveContactSort(filters.SortBy, &args, &argIndex)
	direction, nulls := "DESC", "NULLS FIRST"
	if filters.Reverse {
		direction, nulls = "ASC", "NULLS LAST"
	}
	// Same rule as Search: the count lateral costs a scan, so it is joined only
	// when a filter or the sort actually reads it.
	campaignCountJoin := ""
	if filters.MinCampaigns != nil || filters.MaxCampaigns != nil || sortName == "campaign_count" {
		campaignCountJoin = campaignCountLateral
	}

	whereSQL := ""
	if len(fq.clauses) > 0 {
		whereSQL = "WHERE " + strings.Join(fq.clauses, " AND ")
	}

	// max+1 so the caller can report "more than max match" instead of silently
	// acting on a truncated set.
	query := fmt.Sprintf(`
		SELECT c.id
		FROM contacts c
		%s
		%s
		ORDER BY %s %s %s, c.id %s
		LIMIT $%d
	`, campaignCountJoin, whereSQL, spec.expr, direction, nulls, direction, argIndex)
	args = append(args, max+1)

	rows, err := resultDB(ctx, r.DB).Query(ctx, query, args...)
	if err != nil {
		db.CaptureError(err, query, args, "query")
		return nil, errx.InternalError()
	}
	defer rows.Close()

	ids := make([]uuid.UUID, 0, 256)
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			db.CaptureError(err, "", nil, "scan")
			return nil, errx.InternalError()
		}
		ids = append(ids, id)
	}
	if err := rows.Err(); err != nil {
		db.CaptureError(err, query, args, "rows")
		return nil, errx.InternalError()
	}
	return ids, nil
}

func (r *contactRepository) SearchCounts(ctx context.Context, orgID string) (*models.ContactsCounts, *errx.Error) {
	counts := &models.ContactsCounts{Categories: []models.ContactCategoryCount{}}

	scalarQuery := `
		SELECT
			COUNT(*),
			COUNT(*) FILTER (WHERE c.subscribed),
			COUNT(*) FILTER (WHERE NOT c.subscribed),
			COUNT(*) FILTER (WHERE COALESCE(cl.campaign_count, 0) > 0),
			COUNT(*) FILTER (WHERE COALESCE(cl.campaign_count, 0) = 0)
		FROM contacts c
		LEFT JOIN (
			SELECT l.contact_id, COUNT(l.campaign_id) AS campaign_count
			FROM campaign_leads l
			JOIN contacts lc ON lc.id = l.contact_id AND lc.organization_id = $1
			GROUP BY l.contact_id
		) cl ON c.id = cl.contact_id
		WHERE c.organization_id = $1
	`
	if err := resultDB(ctx, r.DB).QueryRow(ctx, scalarQuery, orgID).Scan(
		&counts.Total, &counts.Subscribed, &counts.Unsubscribed,
		&counts.InCampaign, &counts.NotContacted,
	); err != nil {
		db.CaptureError(err, scalarQuery, []any{orgID}, "queryrow")
		return nil, errx.InternalError()
	}

	categoryQuery := `
		SELECT cc.category_id, COUNT(*)
		FROM contact_categories cc
		JOIN contacts c ON c.id = cc.contact_id
		WHERE c.organization_id = $1
		GROUP BY cc.category_id
	`
	rows, err := resultDB(ctx, r.DB).Query(ctx, categoryQuery, orgID)
	if err != nil {
		db.CaptureError(err, categoryQuery, []any{orgID}, "query")
		return nil, errx.InternalError()
	}
	defer rows.Close()
	for rows.Next() {
		var cat models.ContactCategoryCount
		if err := rows.Scan(&cat.CategoryID, &cat.Count); err != nil {
			db.CaptureError(err, categoryQuery, nil, "scan")
			return nil, errx.InternalError()
		}
		counts.Categories = append(counts.Categories, cat)
	}

	return counts, nil
}

// DistinctCustomFieldKeys returns the org's distinct contact custom-field keys,
// frequency-ranked (most common first) then alphabetical, capped at 200. Used
// by the dashboard variable picker to suggest fields contacts actually have.
func (r *contactRepository) DistinctCustomFieldKeys(ctx context.Context, orgID uuid.UUID) ([]string, error) {
	const query = `
		SELECT key
		FROM contacts, jsonb_object_keys(custom_fields) AS key
		WHERE organization_id = $1 AND custom_fields IS NOT NULL AND custom_fields <> '{}'::jsonb
		GROUP BY key
		ORDER BY count(*) DESC, key ASC
		LIMIT 200
	`
	rows, err := resultDB(ctx, r.DB).Query(ctx, query, orgID)
	if err != nil {
		db.CaptureError(err, query, []any{orgID}, "query")
		return nil, err
	}
	defer rows.Close()

	keys := make([]string, 0)
	for rows.Next() {
		var key string
		if err := rows.Scan(&key); err != nil {
			db.CaptureError(err, query, nil, "scan")
			return nil, err
		}
		keys = append(keys, key)
	}
	if err := rows.Err(); err != nil {
		db.CaptureError(err, query, nil, "rows")
		return nil, err
	}
	return keys, nil
}

// leadStatusClause builds the WHERE predicate for a derived lead status inside
// ONE campaign, matching pg_contact Search's read-time derivation exactly:
// unsubscribed > bounced > replied > failed > completed > processing(active) >
// queued(pending). `cp` is the already-bound placeholder for that campaign id
// (e.g. "$5"). Returns "" for an unknown status (the caller then applies no lead
// filter).
func leadStatusClause(status, cp string) string {
	// EXISTS a progress row for (this campaign, this contact) with `col` set.
	has := func(col string) string {
		return fmt.Sprintf(
			"EXISTS (SELECT 1 FROM campaign_contact_progress p WHERE p.campaign_id = %s AND p.contact_id = c.id AND p.%s IS NOT NULL)",
			cp, col,
		)
	}
	sent := fmt.Sprintf(
		"EXISTS (SELECT 1 FROM campaign_contact_progress p WHERE p.campaign_id = %s AND p.contact_id = c.id AND p.sent_at IS NOT NULL AND %s)",
		cp, progressIsEmailStep("p"),
	)
	replied, bounced := has("replied_at"), has("bounced_at")
	// failed: a step the mailbox could not send after every retry (sent_at was
	// walked back and the attempt cap is spent).
	failed := fmt.Sprintf(
		"EXISTS (SELECT 1 FROM campaign_contact_progress p WHERE p.campaign_id = %s AND p.contact_id = c.id "+
			"AND p.sent_at IS NULL AND p.failed_at IS NOT NULL AND p.send_attempts >= %d)",
		cp, config.CampaignSendMaxAttempts,
	)
	// allSent: every email step of the campaign has been sent to this contact.
	allSent := fmt.Sprintf(
		"((SELECT COUNT(*) FROM sequences st WHERE st.campaign_id = %[1]s AND st.kind = 'email') > 0 "+
			"AND (SELECT COUNT(*) FROM campaign_contact_progress p WHERE p.campaign_id = %[1]s AND p.contact_id = c.id AND p.sent_at IS NOT NULL AND "+progressIsEmailStep("p")+") "+
			">= (SELECT COUNT(*) FROM sequences st WHERE st.campaign_id = %[1]s AND st.kind = 'email'))",
		cp,
	)
	undeliverable := undeliverableClause(cp)
	skipped := providerSkippedClause(cp)
	held := leadHeldClause(cp)
	allSent = "(" + allSent + " AND NOT EXISTS (SELECT 1 FROM campaign_leads recovery WHERE recovery.campaign_id=" + cp + " AND recovery.contact_id=c.id AND recovery.send_outcome_pending_at IS NOT NULL))"
	switch status {
	case models.LeadStatusUnsubscribed:
		return "NOT c.subscribed"
	case models.LeadStatusBounced:
		return fmt.Sprintf("(c.subscribed AND %s)", bounced)
	case models.LeadStatusReplied:
		return fmt.Sprintf("(c.subscribed AND NOT %s AND %s)", bounced, replied)
	case models.LeadStatusFailed:
		return fmt.Sprintf("(c.subscribed AND NOT %s AND NOT %s AND %s)", bounced, replied, failed)
	case models.LeadStatusCompleted:
		return fmt.Sprintf("(c.subscribed AND NOT %s AND NOT %s AND NOT %s AND %s AND %s)", bounced, replied, failed, sent, allSent)
	case models.LeadStatusPaused:
		// Below completed and above everything still in flight: a lead with
		// every step sent is done whether or not someone parked it, while one
		// mid-sequence reads as held rather than as processing or queued.
		return fmt.Sprintf("(c.subscribed AND NOT %s AND NOT %s AND NOT %s AND NOT (%s AND %s) AND %s)", bounced, replied, failed, sent, allSent, held)
	case models.LeadStatusActive:
		return fmt.Sprintf("(c.subscribed AND NOT %s AND NOT %s AND NOT %s AND %s AND NOT %s AND NOT %s AND NOT %s)", bounced, replied, failed, sent, allSent, held, skipped)
	case models.LeadStatusSkipped:
		return fmt.Sprintf("(c.subscribed AND NOT %s AND NOT %s AND NOT %s AND NOT (%s AND %s) AND NOT %s AND %s)", bounced, replied, failed, sent, allSent, held, skipped)
	case models.LeadStatusUndeliverable:
		return fmt.Sprintf("(c.subscribed AND NOT %s AND NOT %s AND NOT %s AND NOT %s AND NOT %s AND NOT %s AND %s)", bounced, replied, failed, sent, held, skipped, undeliverable)
	case models.LeadStatusPending:
		return fmt.Sprintf("(c.subscribed AND NOT %s AND NOT %s AND NOT %s AND NOT %s AND NOT %s AND NOT %s AND NOT %s)", bounced, replied, failed, sent, held, skipped, undeliverable)
	default:
		return ""
	}
}

// activeElsewhereClause matches a contact `c` whose sequence is still in
// flight (queued, processing or held) in a launched, unfinished campaign other
// than campaignCol, by the same derivation the Leads view shows.
func activeElsewhereClause(campaignCol string) string {
	const cp = "ol.campaign_id"
	return `EXISTS (SELECT 1 FROM campaign_leads ol JOIN campaigns oc ON oc.id = ol.campaign_id
		WHERE ol.contact_id = c.id AND oc.organization_id = c.organization_id
		  AND ol.campaign_id <> ` + campaignCol + ` AND oc.status NOT IN ('draft', 'completed')
		  AND (` + leadStatusClause(models.LeadStatusPending, cp) + ` OR ` + leadStatusClause(models.LeadStatusActive, cp) +
		` OR ` + leadStatusClause(models.LeadStatusPaused, cp) + `))`
}

// leadHeldClause is the "this lead's flow is parked right now" predicate for a
// contact-scoped query, built on the one definition of live in liveHold. The
// Leads-view status filter, the scope-chip counts and the row-level status all
// have to agree to the second, and a dated hold stops counting the moment it
// expires without anything having to write. `cp` is the bound campaign-id
// placeholder.
func leadHeldClause(cp string) string {
	return fmt.Sprintf(
		"EXISTS (SELECT 1 FROM campaign_leads hl WHERE hl.campaign_id = %s AND hl.contact_id = c.id AND %s)",
		cp, effectiveLeadHold("hl"),
	)
}

// CampaignLeadCounts returns per-status lead totals for one campaign (the
// campaign Leads view scope chips). A single aggregate over the campaign's
// leads joined to their contact and a rolled-up view of their progress, so the
// buckets follow the same unsubscribed > bounced > replied > failed >
// completed > paused > skipped > processing > undeliverable > queued priority as the
// row-level derived status.
// Scoped to the org through the contacts join.
// leadEngagementClause builds the WHERE predicate for one engagement filter
// value inside ONE campaign (`cp` is that campaign's bound placeholder). An
// open counts only when it is human: opened_machine marks automated fetches,
// the same split the analytics summary reports as machine opens. The negative
// forms require at least one sent step, so a lead never emailed matches
// neither side. Returns "" for an unknown value.
func leadEngagementClause(engagement, cp string) string {
	has := func(cond string) string {
		return fmt.Sprintf(
			"EXISTS (SELECT 1 FROM campaign_contact_progress p WHERE p.campaign_id = %s AND p.contact_id = c.id AND %s)",
			cp, cond,
		)
	}
	sent := has("p.sent_at IS NOT NULL AND " + progressIsEmailStep("p"))
	opened := has("p.opened_at IS NOT NULL AND NOT p.opened_machine")
	clicked := has("p.clicked_at IS NOT NULL")
	replied := has("p.replied_at IS NOT NULL")
	bounced := has("p.bounced_at IS NOT NULL")
	switch engagement {
	case models.LeadEngagementOpened:
		return opened
	case models.LeadEngagementNotOpened:
		return fmt.Sprintf("(%s AND NOT %s)", sent, opened)
	case models.LeadEngagementClicked:
		return clicked
	case models.LeadEngagementNotClicked:
		return fmt.Sprintf("(%s AND NOT %s)", sent, clicked)
	case models.LeadEngagementReplied:
		return replied
	case models.LeadEngagementNotReplied:
		return fmt.Sprintf("(%s AND NOT %s)", sent, replied)
	case models.LeadEngagementBounced:
		return bounced
	default:
		return ""
	}
}

func (r *contactRepository) CampaignLeadCounts(ctx context.Context, orgID, campaignID string) (*models.CampaignLeadCounts, *errx.Error) {
	// A lead is "done" (completed) when every email step has been sent and it
	// hasn't replied or bounced; "processing" when some but not all steps sent.
	done := "(ts.total_steps > 0 AND COALESCE(pr.sent_steps, 0) >= ts.total_steps) AND NOT " + recoveryPausedLeadSQL("cl")
	const live = "c.subscribed AND NOT COALESCE(pr.has_bounced, false) AND NOT COALESCE(pr.has_replied, false) AND NOT COALESCE(pr.has_failed, false)"
	// The same definition of live the row status and the status filter read.
	held := effectiveLeadHold("cl")
	query := fmt.Sprintf(`
		SELECT
			COUNT(*) AS total,
			COUNT(*) FILTER (WHERE NOT c.subscribed) AS unsubscribed,
			COUNT(*) FILTER (WHERE c.subscribed AND COALESCE(pr.has_bounced, false)) AS bounced,
			COUNT(*) FILTER (WHERE c.subscribed AND NOT COALESCE(pr.has_bounced, false) AND COALESCE(pr.has_replied, false)) AS replied,
			COUNT(*) FILTER (WHERE c.subscribed AND NOT COALESCE(pr.has_bounced, false) AND NOT COALESCE(pr.has_replied, false) AND COALESCE(pr.has_failed, false)) AS failed,
			COUNT(*) FILTER (WHERE %[2]s AND COALESCE(pr.has_sent, false) AND (%[1]s)) AS completed,
			COUNT(*) FILTER (WHERE %[2]s AND NOT (COALESCE(pr.has_sent, false) AND (%[1]s)) AND %[4]s) AS paused,
			COUNT(*) FILTER (WHERE %[2]s AND COALESCE(pr.has_sent, false) AND NOT (%[1]s) AND NOT %[4]s AND NOT %[6]s) AS processing,
			COUNT(*) FILTER (WHERE %[2]s AND NOT (COALESCE(pr.has_sent, false) AND (%[1]s)) AND NOT %[4]s AND %[6]s) AS skipped,
			COUNT(*) FILTER (WHERE %[2]s AND NOT COALESCE(pr.has_sent, false) AND NOT %[4]s AND NOT %[6]s AND %[3]s) AS undeliverable,
			COUNT(*) FILTER (WHERE %[2]s AND NOT COALESCE(pr.has_sent, false) AND NOT %[4]s AND NOT %[6]s AND NOT %[3]s) AS queued,
			COUNT(*) FILTER (WHERE COALESCE(pr.has_sent, false)) AS contacted,
			COUNT(*) FILTER (WHERE COALESCE(pr.has_opened, false)) AS opened,
			COUNT(*) FILTER (WHERE COALESCE(pr.has_clicked, false)) AS clicked,
			COUNT(*) FILTER (WHERE COALESCE(pr.has_replied, false)) AS replied_any,
			COUNT(*) FILTER (WHERE c.esp_provider = 'gmail') AS provider_gmail,
			COUNT(*) FILTER (WHERE c.esp_provider = 'outlook') AS provider_outlook,
			COUNT(*) FILTER (WHERE c.esp_provider = 'other' OR (c.esp_provider = '' AND c.esp_resolved_at IS NOT NULL)) AS provider_other,
			COUNT(*) FILTER (WHERE c.esp_provider = '' AND c.esp_resolved_at IS NULL) AS provider_undetected
		FROM campaign_leads cl
		JOIN contacts c ON c.id = cl.contact_id AND c.organization_id = $2
		CROSS JOIN (SELECT COUNT(*) AS total_steps FROM sequences st WHERE st.campaign_id = $1 AND st.kind = 'email') ts
		LEFT JOIN LATERAL (
			SELECT
				bool_or(p.sent_at IS NOT NULL AND %[5]s) AS has_sent,
				bool_or(p.replied_at IS NOT NULL) AS has_replied,
				bool_or(p.bounced_at IS NOT NULL) AS has_bounced,
				bool_or(p.opened_at IS NOT NULL AND NOT p.opened_machine) AS has_opened,
				bool_or(p.clicked_at IS NOT NULL) AS has_clicked,
				bool_or(p.sent_at IS NULL AND p.failed_at IS NOT NULL AND p.send_attempts >= $3) AS has_failed,
				COUNT(*) FILTER (WHERE p.sent_at IS NOT NULL AND %[5]s) AS sent_steps
			FROM campaign_contact_progress p
			WHERE p.campaign_id = cl.campaign_id AND p.contact_id = cl.contact_id
		) pr ON true
		WHERE cl.campaign_id = $1
	`, done, live, undeliverableClause("$1"), held, progressIsEmailStep("p"), providerSkippedClause("$1"))
	out := &models.CampaignLeadCounts{}
	if err := resultDB(ctx, r.DB).QueryRow(ctx, query, campaignID, orgID, config.CampaignSendMaxAttempts).Scan(
		&out.Total, &out.Unsubscribed, &out.Bounced, &out.Replied, &out.Failed, &out.Completed, &out.Paused, &out.Processing, &out.Skipped, &out.Undeliverable, &out.Queued,
		&out.Contacted, &out.Opened, &out.Clicked, &out.RepliedAny,
		&out.Providers.Google, &out.Providers.Microsoft, &out.Providers.Other, &out.Providers.Undetected,
	); err != nil {
		if err == pgx.ErrNoRows {
			return out, nil
		}
		db.CaptureError(err, query, []any{campaignID, orgID}, "queryrow")
		return nil, errx.InternalError()
	}
	return out, nil
}

func (r *contactRepository) Update(ctx context.Context, userID, contactID string, orgID uuid.UUID, data *models.UpdateContact) (*models.Contact, *errx.Error) {
	var patchFields map[string]string
	if data.CustomFields != nil {
		patchFields = *data.CustomFields
	}
	social, xerr := parseContactSocial(data.Social, patchFields)
	if xerr != nil {
		return nil, xerr
	}
	tx, err := beginResultTx(ctx, r.DB)
	if err != nil {
		db.CaptureError(err, "", nil, "begin")
		return nil, errx.InternalError()
	}
	defer tx.Rollback(ctx)

	// Validate contact existence and fetch current data
	var c models.Contact
	var campaignsJSON []byte
	// The owner is read for the email-uniqueness check: the unique index is
	// (user_id, lower(email)), which an org-scoped check alone does not cover
	// for a member who owns contacts in more than one workspace.
	var ownerID uuid.UUID

	query := `
		SELECT 
			c.id, c.first_name, c.last_name, c.email, c.company, c.phone,
			c.custom_fields, c.subscribed, c.updated_at, c.created_at, c.user_id,
			COALESCE(
				(
					SELECT json_agg(json_build_object('id', cam.id, 'name', cam.name))
					FROM campaign_leads cl2
					JOIN campaigns cam ON cl2.campaign_id = cam.id
					WHERE cl2.contact_id = c.id AND cam.organization_id = $2
				),
				'[]'::json
			) AS campaigns
		FROM contacts c
		WHERE c.id = $1 AND c.organization_id = $2
		`

	params := []any{
		contactID,
		orgID,
	}

	err = tx.QueryRow(
		ctx,
		query,
		params...,
	).Scan(
		&c.ID, &c.FirstName, &c.LastName, &c.Email,
		&c.Company, &c.Phone, &c.CustomFields, &c.Subscribed,
		&c.UpdatedAt, &c.CreatedAt, &ownerID, &campaignsJSON,
	)
	if err == pgx.ErrNoRows {
		return nil, errx.ErrNotFound
	}
	if err != nil {
		db.CaptureError(err, query, params, "queryrow")
		return nil, errx.InternalError()
	}

	// Membership changes, written to the activity timeline before commit.
	var campaignsAdded, campaignsRemoved, categoriesAdded, categoriesRemoved []contactLink

	// Unmarshal current campaigns
	if len(campaignsJSON) > 0 {
		var campaigns []struct {
			ID   string `json:"id"`
			Name string `json:"name"`
		}
		if err := json.Unmarshal(campaignsJSON, &campaigns); err != nil {
			errs.CaptureException(err)
			return nil, errx.InternalError()
		}
		c.Campaigns = make([]models.MiniCampaign, len(campaigns))
		for i, camp := range campaigns {
			c.Campaigns[i] = models.MiniCampaign{
				ID:   camp.ID,
				Name: camp.Name,
			}
		}
	} else {
		c.Campaigns = make([]models.MiniCampaign, 0)
	}

	// Build update query for contacts table
	var setClauses []string
	var args []interface{}
	argIndex := 1

	// The address is the contact's identity: a changed one is checked for a
	// collision here rather than left to the unique index, which surfaces as a
	// 500, and it invalidates every verdict and observation the old mailbox
	// earned (reset below, with the evidence rows dropped after the update).
	emailChanged := false
	if data.Email != nil {
		next, ok := email.Normalize(*data.Email)
		if !ok {
			return nil, errx.ErrEmail
		}
		// Two different comparisons. A stored address that predates
		// normalization can differ from `next` only in case, which is still a
		// write (the row is normalized) but not a different mailbox, so it must
		// not throw away a verdict the address earned.
		if next != c.Email {
			setClauses = append(setClauses, fmt.Sprintf("email = $%d", argIndex))
			args = append(args, next)
			argIndex++
		}
		if next != strings.ToLower(c.Email) {
			var taken bool
			dupQ := `SELECT EXISTS (
				SELECT 1 FROM contacts
				WHERE email <> '' AND LOWER(email) = $1 AND id <> $2 AND (organization_id = $3 OR user_id = $4)
			)`
			dupP := []any{next, contactID, orgID, ownerID}
			if err := tx.QueryRow(ctx, dupQ, dupP...).Scan(&taken); err != nil {
				db.CaptureError(err, dupQ, dupP, "queryrow")
				return nil, errx.InternalError()
			}
			if taken {
				return nil, errx.ErrContactEmailTaken
			}
			emailChanged = true
			setClauses = append(setClauses,
				"verification_status = 'unknown'",
				"verification_sub_status = ''",
				"verification_reason = ''",
				"verification_source = ''",
				"verification_provider = ''",
				"is_catch_all = false",
				"verification_checked_at = NULL",
				"verification_check_status = ''",
				"verification_confidence = 0",
				"verification_evidence_at = NULL",
				// The ledger the verdict is scored from is wiped below, and
				// this is the watermark that keeps it wiped: the delivery
				// credit job re-derives 'delivered' rows from every step ever
				// sent, so without it the old mailbox's deliveries come back on
				// the next pass and hand the new address a verdict it never
				// earned.
				"verification_evidence_reset_at = NOW()",
				// The inbox host belongs to the old domain; clearing it puts
				// the contact back in front of the provider sweep.
				"mail_host = ''",
				"esp_provider = ''",
				"esp_resolved_at = NULL",
			)
		}
	}

	// Update fields if provided
	if data.FirstName != nil {
		setClauses = append(setClauses, fmt.Sprintf("first_name = $%d", argIndex))
		args = append(args, *data.FirstName)
		argIndex++
	}
	if data.LastName != nil {
		setClauses = append(setClauses, fmt.Sprintf("last_name = $%d", argIndex))
		args = append(args, *data.LastName)
		argIndex++
	}
	if data.Company != nil {
		setClauses = append(setClauses, fmt.Sprintf("company = $%d", argIndex))
		args = append(args, *data.Company)
		argIndex++
	}
	if data.Phone != nil {
		setClauses = append(setClauses, fmt.Sprintf("phone = $%d", argIndex))
		args = append(args, *data.Phone)
		argIndex++
	}
	if data.Subscribed != nil {
		setClauses = append(setClauses, fmt.Sprintf("subscribed = $%d", argIndex))
		args = append(args, *data.Subscribed)
		argIndex++
	}
	if data.CustomFields != nil {
		incoming, xerr := normalizeCustomFields(*data.CustomFields)
		if xerr != nil {
			return nil, xerr
		}
		// Merge existing custom_fields with updates
		mergedFields := make(map[string]string)
		for k, v := range c.CustomFields {
			mergedFields[k] = v
		}
		for k, v := range incoming {
			if v == "" {
				delete(mergedFields, k) // Remove key if value is empty
			} else {
				mergedFields[k] = v // Update or add key
			}
		}
		setClauses = append(setClauses, fmt.Sprintf("custom_fields = $%d", argIndex))
		args = append(args, mergedFields)
		argIndex++
	}

	// Always update updated_at
	setClauses = append(setClauses, "updated_at = NOW()")

	// If no fields to update, skip contacts table update
	var updatedContact models.Contact
	if len(setClauses) > 1 { // >1 because updated_at is always included
		args = append(args, contactID, orgID)
		query := fmt.Sprintf(`
			UPDATE contacts
			SET %s
			WHERE id = $%d AND organization_id = $%d
			RETURNING id, first_name, last_name, email, company, phone, custom_fields, subscribed, updated_at, created_at`,
			strings.Join(setClauses, ", "), argIndex, argIndex+1)
		err = tx.QueryRow(ctx, query, args...).Scan(
			&updatedContact.ID, &updatedContact.FirstName, &updatedContact.LastName, &updatedContact.Email,
			&updatedContact.Company, &updatedContact.Phone, &updatedContact.CustomFields, &updatedContact.Subscribed,
			&updatedContact.UpdatedAt, &updatedContact.CreatedAt,
		)
		if err != nil {
			if err == pgx.ErrNoRows {
				return nil, errx.ErrNotFound
			}
			// The collision check above is a read, so two edits moving two
			// contacts onto one address can both pass it and the index
			// decides. The loser gets the same answer it would have got a
			// moment earlier rather than a 500.
			if isUniqueViolation(err) {
				return nil, errx.ErrContactEmailTaken
			}
			db.CaptureError(err, query, args, "queryrow")
			return nil, errx.InternalError()
		}
	} else {
		updatedContact = c // No fields updated, use existing contact
	}
	if !social.empty() {
		if err := writeContactSocial(ctx, tx, orgID, updatedContact.ID, social, false); err != nil {
			return nil, errx.InternalError()
		}
	}
	attachContactSocial(ctx, tx, &orgID, []*models.Contact{&updatedContact})

	// The evidence ledger is a record of what a mailbox did, so it follows the
	// address rather than the row. Leaving it would let the scorer hand the new
	// address a verdict earned by the old one.
	if emailChanged {
		if _, err := tx.Exec(ctx, `DELETE FROM contact_verification_evidence WHERE contact_id = $1`, contactID); err != nil {
			db.CaptureError(err, "", nil, "verification evidence wipe")
			return nil, errx.InternalError()
		}
	}

	// Campaigns are organization assets: scoping membership by the caller made a
	// teammate's add/remove a silent no-op on campaigns they did not create
	// (issue #187).
	if data.Campaigns != nil {
		want, perr := parseUUIDList(data.Campaigns)
		if perr != nil {
			return nil, perr
		}
		wantIDs := make([]string, len(want))
		for i, id := range want {
			wantIDs[i] = id.String()
		}

		currentCampaignIDs := make([]string, len(updatedContact.Campaigns))
		for i, c := range updatedContact.Campaigns {
			currentCampaignIDs[i] = c.ID
		}

		toInsert := utils.Difference(wantIDs, currentCampaignIDs)
		toDelete := utils.Difference(currentCampaignIDs, wantIDs)

		if len(toDelete) > 0 {
			// Record the removal so linked-segment enrolment does not re-add
			// the pair; a later manual add clears it again.
			query = `
				WITH gone AS (
					DELETE FROM campaign_leads cl
					USING campaigns cam
					WHERE cl.contact_id = $1
					  AND cl.campaign_id = cam.id
					  AND cam.id = ANY($2::uuid[])
					  AND cam.organization_id = $3
					RETURNING cl.contact_id, cl.campaign_id
				), mark AS (
					INSERT INTO campaign_lead_removals (campaign_id, contact_id)
					SELECT campaign_id, contact_id FROM gone
					ON CONFLICT (campaign_id, contact_id) DO UPDATE SET created_at = now()
				)
				SELECT campaign_id FROM gone
			`
			params := []any{contactID, toDelete, orgID}
			rows, err := tx.Query(ctx, query, params...)
			if err != nil {
				db.CaptureError(err, query, params, "exec")
				return nil, errx.InternalError()
			}
			removed, err := collectLinks(rows, c.ID)
			if err != nil {
				db.CaptureError(err, query, params, "returning")
				return nil, errx.InternalError()
			}
			campaignsRemoved = append(campaignsRemoved, removed...)
		}

		if len(toInsert) > 0 {
			query = `
				WITH cleared AS (
					DELETE FROM campaign_lead_removals r
					USING campaigns cam
					WHERE r.contact_id = $1
					  AND r.campaign_id = cam.id
					  AND cam.id = ANY($2::uuid[])
					  AND cam.organization_id = $3
				)
				INSERT INTO campaign_leads (contact_id, campaign_id)
				SELECT $1, cam.id
				FROM campaigns cam
				WHERE cam.id = ANY($2::uuid[]) AND cam.organization_id = $3
				ON CONFLICT (campaign_id, contact_id) DO NOTHING
				RETURNING campaign_id
			`
			params := []any{contactID, toInsert, orgID}
			rows, err := tx.Query(ctx, query, params...)
			if err != nil {
				db.CaptureError(err, query, params, "exec")
				return nil, errx.InternalError()
			}
			added, err := collectLinks(rows, c.ID)
			if err != nil {
				db.CaptureError(err, query, params, "returning")
				return nil, errx.InternalError()
			}
			campaignsAdded = append(campaignsAdded, added...)
			// No claim to make here: toInsert is the difference against the
			// contact's current membership, so it never names a campaign they
			// are already a lead of.
		}
	}

	// Always re-read campaigns so the response carries current membership even
	// when the request touched other fields (a nil slice marshals to `null`,
	// which the dashboard then caches and reads `.campaigns.map` off).
	var newCampaignsJSON []byte
	query = `
		SELECT COALESCE(
			(
				SELECT json_agg(json_build_object('id', cam.id, 'name', cam.name))
				FROM campaign_leads cl
				JOIN campaigns cam ON cl.campaign_id = cam.id
				WHERE cl.contact_id = $1 AND cam.organization_id = $2
			),
			'[]'::json
		)
	`

	params = []any{
		contactID,
		orgID,
	}

	if err = tx.QueryRow(ctx, query, params...).Scan(&newCampaignsJSON); err != nil {
		db.CaptureError(err, query, params, "queryrow")
		return nil, errx.InternalError()
	}
	updatedContact.Campaigns = make([]models.MiniCampaign, 0)
	if len(newCampaignsJSON) > 0 {
		var campaigns []struct {
			ID   string `json:"id"`
			Name string `json:"name"`
		}
		if err := json.Unmarshal(newCampaignsJSON, &campaigns); err != nil {
			errs.CaptureException(err)
			return nil, errx.InternalError()
		}
		for _, c := range campaigns {
			updatedContact.Campaigns = append(updatedContact.Campaigns, models.MiniCampaign{
				ID:   c.ID,
				Name: c.Name,
			})
		}
	}

	// Categories. Two modes supported on the request:
	//   - `categories: [..]` → set absolute (full replace).
	//   - `add_categories / remove_categories` → diff style.
	// When the absolute form is non-nil it wins; the diff is ignored.
	categoriesChanged := false
	if data.Categories != nil {
		ids, perr := parseUUIDList(data.Categories)
		if perr != nil {
			return nil, perr
		}
		// Drop everything not in the (workspace-owned) wanted set, then insert
		// the rest; RETURNING on both sides is what feeds the timeline.
		drows, err := tx.Query(ctx, `
			DELETE FROM contact_categories
			WHERE contact_id = $1
			  AND category_id NOT IN (SELECT id FROM categories WHERE id = ANY($2) AND organization_id = $3)
			RETURNING category_id
		`, contactID, ids, orgID)
		if err != nil {
			db.CaptureError(err, "", nil, "categories wipe")
			return nil, errx.InternalError()
		}
		removed, err := collectLinks(drows, c.ID)
		if err != nil {
			db.CaptureError(err, "", nil, "categories wipe returning")
			return nil, errx.InternalError()
		}
		categoriesRemoved = append(categoriesRemoved, removed...)
		if len(ids) > 0 {
			irows, err := tx.Query(ctx, `
				INSERT INTO contact_categories (contact_id, category_id)
				SELECT $1, cat.id
				FROM   categories cat
				WHERE  cat.id = ANY($2) AND cat.organization_id = $3
				ON CONFLICT (contact_id, category_id) DO NOTHING
				RETURNING category_id
			`, contactID, ids, orgID)
			if err != nil {
				db.CaptureError(err, "", nil, "categories insert")
				return nil, errx.InternalError()
			}
			added, err := collectLinks(irows, c.ID)
			if err != nil {
				db.CaptureError(err, "", nil, "categories insert returning")
				return nil, errx.InternalError()
			}
			categoriesAdded = append(categoriesAdded, added...)
		}
		categoriesChanged = true
	} else {
		if len(data.AddCategories) > 0 {
			ids, perr := parseUUIDList(data.AddCategories)
			if perr != nil {
				return nil, perr
			}
			irows, err := tx.Query(ctx, `
				INSERT INTO contact_categories (contact_id, category_id)
				SELECT $1, cat.id
				FROM   categories cat
				WHERE  cat.id = ANY($2) AND cat.organization_id = $3
				ON CONFLICT (contact_id, category_id) DO NOTHING
				RETURNING category_id
			`, contactID, ids, orgID)
			if err != nil {
				db.CaptureError(err, "", nil, "categories add")
				return nil, errx.InternalError()
			}
			added, err := collectLinks(irows, c.ID)
			if err != nil {
				db.CaptureError(err, "", nil, "categories add returning")
				return nil, errx.InternalError()
			}
			categoriesAdded = append(categoriesAdded, added...)
			categoriesChanged = true
		}
		if len(data.RemoveCategories) > 0 {
			ids, perr := parseUUIDList(data.RemoveCategories)
			if perr != nil {
				return nil, perr
			}
			drows, err := tx.Query(ctx, `
				DELETE FROM contact_categories
				WHERE contact_id = $1 AND category_id = ANY($2)
				RETURNING category_id
			`, contactID, ids)
			if err != nil {
				db.CaptureError(err, "", nil, "categories remove")
				return nil, errx.InternalError()
			}
			removed, err := collectLinks(drows, c.ID)
			if err != nil {
				db.CaptureError(err, "", nil, "categories remove returning")
				return nil, errx.InternalError()
			}
			categoriesRemoved = append(categoriesRemoved, removed...)
			categoriesChanged = true
		}
	}

	// Always re-read categories so the response reflects current state
	// (cheap, indexed lookup).
	if categoriesChanged || updatedContact.Categories == nil {
		var catJSON []byte
		if err := tx.QueryRow(ctx, `
			SELECT COALESCE(
				(
					SELECT json_agg(json_build_object('id', cat.id, 'title', cat.title, 'color', cat.color) ORDER BY cat.position ASC, cat.title ASC)
					FROM contact_categories cc
					JOIN categories cat ON cc.category_id = cat.id
					WHERE cc.contact_id = $1 AND cat.organization_id = $2
				),
				'[]'::json
			)
		`, contactID, orgID).Scan(&catJSON); err != nil {
			db.CaptureError(err, "", nil, "categories reload")
			return nil, errx.InternalError()
		}
		updatedContact.Categories = make([]models.MiniCategory, 0)
		if len(catJSON) > 0 {
			if err := json.Unmarshal(catJSON, &updatedContact.Categories); err != nil {
				errs.CaptureException(err)
				return nil, errx.InternalError()
			}
		}
	}

	actor := actorID(userID)
	for _, w := range []struct {
		typ   models.ActivityType
		links []contactLink
		log   func(context.Context, activityWriter, uuid.UUID, *uuid.UUID, models.ActivityType, []contactLink) error
	}{
		{models.ActivityCampaignAdded, campaignsAdded, logCampaignLinks},
		{models.ActivityCampaignRemoved, campaignsRemoved, logCampaignLinks},
		{models.ActivityCategoryAdded, categoriesAdded, logCategoryLinks},
		{models.ActivityCategoryRemoved, categoriesRemoved, logCategoryLinks},
	} {
		if err := w.log(ctx, tx, orgID, actor, w.typ, w.links); err != nil {
			db.CaptureError(err, "", nil, string(w.typ)+" activity")
			return nil, errx.InternalError()
		}
	}

	if err := tx.Commit(ctx); err != nil {
		db.CaptureError(err, "", nil, "commit")
		return nil, errx.InternalError()
	}

	return &updatedContact, nil
}

func (r *contactRepository) BulkUpdate(ctx context.Context, userID string, orgID uuid.UUID, data *models.BulkEditContactsData) ([]models.Contact, *errx.Error) {
	tx, err := beginResultTx(ctx, r.DB)
	if err != nil {
		db.CaptureError(err, "", nil, "begin")
		return nil, errx.InternalError()
	}
	defer tx.Rollback(ctx)

	b := &pgx.Batch{}

	if data.Subscribe != nil {
		b.Queue(`UPDATE contacts
		         SET subscribed = $1, updated_at = NOW()
		         WHERE organization_id = $2 AND id = ANY($3)`,
			*data.Subscribe, orgID, data.Contacts)
	}

	// Membership changes run outside the batch: their RETURNING rows are what
	// the activity timeline records. Campaigns are organization assets:
	// scoping them by the caller made a teammate's "add to campaign" a silent
	// no-op on campaigns they did not create.
	actor := actorID(userID)
	link := func(sql string, typ models.ActivityType, log func(context.Context, activityWriter, uuid.UUID, *uuid.UUID, models.ActivityType, []contactLink) error, args ...any) *errx.Error {
		rows, err := tx.Query(ctx, sql, args...)
		if err != nil {
			db.CaptureError(err, sql, args, "bulk link")
			return errx.InternalError()
		}
		links, err := collectLinkPairs(rows)
		if err != nil {
			db.CaptureError(err, sql, args, "bulk link returning")
			return errx.InternalError()
		}
		if err := log(ctx, tx, orgID, actor, typ, links); err != nil {
			db.CaptureError(err, "", nil, string(typ)+" activity")
			return errx.InternalError()
		}
		return nil
	}
	if len(data.RemoveCampaigns) > 0 {
		// Only pairs that actually held a lead are recorded as removals, so
		// the automatic segment enrolment never re-adds a hand-removed lead
		// while contacts merely listed in the request stay eligible, unless
		// the caller holds the listed contacts out.
		held := `SELECT campaign_id, contact_id FROM gone`
		if data.HoldOutListed {
			held = `SELECT cam.id, c.id FROM contacts c, campaigns cam
		         WHERE c.organization_id = $1 AND cam.organization_id = $1
		           AND c.id = ANY($2) AND cam.id = ANY($3)`
		}
		if xerr := link(`WITH gone AS (
		         DELETE FROM campaign_leads cl
		         USING contacts c, campaigns cam
		         WHERE cl.contact_id = c.id
		           AND cl.campaign_id = cam.id
		           AND c.organization_id = $1
		           AND cam.organization_id = $1
		           AND cl.contact_id = ANY($2)
		           AND cl.campaign_id = ANY($3)
		         RETURNING cl.contact_id, cl.campaign_id
		         ), mark AS (
		         INSERT INTO campaign_lead_removals (campaign_id, contact_id)
		         `+held+`
		         ON CONFLICT (campaign_id, contact_id) DO UPDATE SET created_at = now()
		         )
		         SELECT contact_id, campaign_id FROM gone`,
			models.ActivityCampaignRemoved, logCampaignLinks, orgID, data.Contacts, data.RemoveCampaigns); xerr != nil {
			return nil, xerr
		}
	}

	if len(data.AddCampaigns) > 0 {
		// A skipped pair is left exactly as it was, its removal record included.
		skip := ""
		if data.SkipActiveInOtherCampaigns {
			skip = " AND NOT " + activeElsewhereClause("cam.id")
		}
		// A manual add clears the removal record: the user changed their mind,
		// so linked segments may manage this pair again.
		if xerr := link(`WITH cleared AS (
		         DELETE FROM campaign_lead_removals r
		         USING contacts c, campaigns cam
		         WHERE r.contact_id = c.id
		           AND r.campaign_id = cam.id
		           AND c.organization_id = $1
		           AND cam.organization_id = $1
		           AND r.contact_id = ANY($2)
		           AND r.campaign_id = ANY($3::uuid[])`+skip+`
		         )
		         INSERT INTO campaign_leads (contact_id, campaign_id)
		         SELECT c.id, cam.id
		         FROM contacts c
		         CROSS JOIN campaigns cam
		         WHERE c.organization_id = $1
		           AND c.id = ANY($2)
		           AND cam.id = ANY($3::uuid[])
		           AND cam.organization_id = $1`+skip+`
		         ON CONFLICT DO NOTHING
		         RETURNING contact_id, campaign_id`,
			models.ActivityCampaignAdded, logCampaignLinks, orgID, data.Contacts, data.AddCampaigns); xerr != nil {
			return nil, xerr
		}
		// Claims leads a linked segment had enrolled, so detaching that
		// segment later leaves hand-picked leads alone.
		claim := claimLeadsManualSQL
		if data.SkipActiveInOtherCampaigns {
			claim += ` AND NOT EXISTS (SELECT 1 FROM contacts c WHERE c.id = campaign_leads.contact_id AND ` +
				activeElsewhereClause("campaign_leads.campaign_id") + `)`
		}
		if _, err := tx.Exec(ctx, claim, data.AddCampaigns, data.Contacts, orgID); err != nil {
			db.CaptureError(err, "", nil, "campaign_leads claim")
			return nil, errx.InternalError()
		}
	}

	if len(data.RemoveCategories) > 0 {
		if xerr := link(`DELETE FROM contact_categories cc
		         USING contacts c
		         WHERE cc.contact_id = c.id
		           AND c.organization_id = $1
		           AND cc.contact_id = ANY($2)
		           AND cc.category_id = ANY($3::uuid[])
		         RETURNING cc.contact_id, cc.category_id`,
			models.ActivityCategoryRemoved, logCategoryLinks, orgID, data.Contacts, data.RemoveCategories); xerr != nil {
			return nil, xerr
		}
	}

	if len(data.AddCategories) > 0 {
		if xerr := link(`INSERT INTO contact_categories (contact_id, category_id)
		         SELECT c.id, cat.id
		         FROM contacts c
		         CROSS JOIN categories cat
		         WHERE c.organization_id = $1
		           AND c.id = ANY($2)
		           AND cat.id = ANY($3::uuid[])
		           AND cat.organization_id = $1
		         ON CONFLICT DO NOTHING
		         RETURNING contact_id, category_id`,
			models.ActivityCategoryAdded, logCategoryLinks, orgID, data.Contacts, data.AddCategories); xerr != nil {
			return nil, xerr
		}
	}

	for _, p := range data.Fields {
		// Keys arrive from the UI's bulk field editor; normalize + reject the
		// same way the single-contact writes do so a bulk edit cannot mint a
		// field name nothing else in the product can address.
		p.Key = utils.NormalizeJSONKey(p.Key)
		if !utils.IsValidJSONKey(p.Key) {
			return nil, errx.New(errx.BadRequest,
				"invalid custom field name "+strconv.Quote(p.Key)+": "+utils.JSONKeyRules)
		}
		if p.Type == models.BulkRenameField {
			p.Value = utils.NormalizeJSONKey(p.Value)
			if !utils.IsValidJSONKey(p.Value) {
				return nil, errx.New(errx.BadRequest,
					"invalid custom field name "+strconv.Quote(p.Value)+": "+utils.JSONKeyRules)
			}
		}
		switch p.Type {
		case models.BulkAddField:
			// jsonb_build_object is variadic "any", so it gives Postgres nothing
			// to infer $1/$2 from and the statement is refused before it runs.
			// to_jsonb($2::text) also matches BulkEditField, which stores the
			// value as a JSON string rather than a bare literal.
			b.Queue(`UPDATE contacts
			         SET custom_fields = custom_fields || jsonb_build_object($1::text, to_jsonb($2::text)),
			             updated_at = NOW()
			         WHERE organization_id = $3 AND id = ANY($4)`,
				p.Key, p.Value, orgID, data.Contacts)
		case models.BulkEditField:
			b.Queue(`UPDATE contacts
			         SET custom_fields = jsonb_set(custom_fields, ARRAY[$1], to_jsonb($2::text)),
			             updated_at = NOW()
			         WHERE organization_id = $3 AND id = ANY($4)`,
				p.Key, p.Value, orgID, data.Contacts)
		case models.BulkDeleteField:
			b.Queue(`UPDATE contacts
			         SET custom_fields = custom_fields - $1,
			             updated_at = NOW()
			         WHERE organization_id = $2 AND id = ANY($3)`,
				p.Key, orgID, data.Contacts)
		case models.BulkRenameField:
			b.Queue(`UPDATE contacts
			         SET custom_fields = (custom_fields - $1::text) || jsonb_build_object($2::text, custom_fields -> ($1::text)),
			             updated_at = NOW()
			         WHERE organization_id = $3 AND id = ANY($4)
			           AND custom_fields ? ($1::text)`,
				p.Key, p.Value, orgID, data.Contacts)
		}
	}

	br := tx.SendBatch(ctx, b)

	for i := 0; i < b.Len(); i++ {
		if _, err := br.Exec(); err != nil {
			br.Close()
			db.CaptureError(err, "", nil, "batch exec")
			return nil, errx.InternalError()
		}
	}

	br.Close()

	query := `
		SELECT
			c.id, c.first_name, c.last_name, c.email, c.company, c.phone,
			c.custom_fields, c.subscribed, c.updated_at, c.created_at,
			COALESCE(
				(
					SELECT json_agg(json_build_object('id', cam.id, 'name', cam.name))
					FROM campaign_leads cl
					JOIN campaigns cam ON cl.campaign_id = cam.id
					WHERE cl.contact_id =c.id AND cam.organization_id = $2
				),
				'[]'::json
			) AS campaigns,
			COALESCE(
				(
					SELECT json_agg(json_build_object('id', cat.id, 'title', cat.title, 'color', cat.color) ORDER BY cat.position ASC, cat.title ASC)
					FROM contact_categories cc
					JOIN categories cat ON cc.category_id = cat.id
					WHERE cc.contact_id = c.id AND cat.organization_id = $2
				),
				'[]'::json
			) AS categories
		FROM contacts c
		WHERE c.organization_id = $2 AND c.id = ANY($1)
	`

	params := []any{
		data.Contacts,
		orgID,
	}
	rows, err := tx.Query(
		ctx,
		query,
		params...,
	)
	if err != nil {
		db.CaptureError(err, "", nil, "fetch updated contacts")
		return nil, errx.InternalError()
	}
	defer rows.Close()

	var updatedContacts []models.Contact

	for rows.Next() {
		var c models.Contact
		var campaignsJSON []byte
		var categoriesJSON []byte

		err := rows.Scan(
			&c.ID, &c.FirstName, &c.LastName, &c.Email,
			&c.Company, &c.Phone, &c.CustomFields, &c.Subscribed,
			&c.UpdatedAt, &c.CreatedAt, &campaignsJSON, &categoriesJSON,
		)
		if err != nil {
			db.CaptureError(err, "", nil, "scan")
			return nil, errx.InternalError()
		}

		// Unmarshal campaigns
		if len(campaignsJSON) > 0 {
			var campaigns []struct {
				ID   string `json:"id"`
				Name string `json:"name"`
			}
			if err := json.Unmarshal(campaignsJSON, &campaigns); err != nil {
				errs.CaptureException(err)
				return nil, errx.InternalError()
			}
			c.Campaigns = make([]models.MiniCampaign, len(campaigns))
			for i, camp := range campaigns {
				c.Campaigns[i] = models.MiniCampaign{
					ID:   camp.ID,
					Name: camp.Name,
				}
			}
		} else {
			c.Campaigns = make([]models.MiniCampaign, 0)
		}

		c.Categories = make([]models.MiniCategory, 0)
		if len(categoriesJSON) > 0 {
			if err := json.Unmarshal(categoriesJSON, &c.Categories); err != nil {
				errs.CaptureException(err)
				return nil, errx.InternalError()
			}
		}

		updatedContacts = append(updatedContacts, c)
	}

	if err := tx.Commit(ctx); err != nil {
		db.CaptureError(err, "", nil, "commit")
		return nil, errx.InternalError()
	}

	return updatedContacts, nil
}

func (r *contactRepository) BulkDelete(ctx context.Context, userID string, orgID uuid.UUID, IDs []string) *errx.Error {
	query := `
		DELETE FROM contacts
		WHERE id = ANY($1) AND organization_id = $2
	`
	params := []any{
		IDs,
		orgID,
	}
	_, err := r.DB.Exec(
		ctx,
		query,
		params...,
	)
	if err != nil {
		db.CaptureError(err, query, params, "exec")
		return errx.InternalError()
	}
	return nil
}

func (r *contactRepository) Delete(ctx context.Context, userID string, orgID uuid.UUID, ID string) *errx.Error {
	query := `
		DELETE FROM contacts
		WHERE id = $1 AND organization_id = $2
	`
	params := []any{
		ID,
		orgID,
	}
	cmd, err := r.DB.Exec(
		ctx,
		query,
		params...,
	)
	if err != nil {
		db.CaptureError(err, query, params, "exec")
		return errx.InternalError()
	}
	if cmd.RowsAffected() == 0 {
		return errx.ErrNotFound
	}
	return nil
}

// GetByEmailsAndUser returns the contacts whose lowercased email is in
// the given list, scoped to a single user. Used by the import path to
// detect collisions before doing the bulk upsert. The map is keyed by
// lowercased email so the caller doesn't have to normalize again.
// MaxImportCategoryNames bounds how many distinct category titles one import
// may introduce. A column of free text mapped to Categories by mistake would
// otherwise mint a category per row.
const MaxImportCategoryNames = 100

// ValidateImportCategoryNames runs ResolveCategoryNames' checks without
// writing, so an import can be refused before it starts.
func ValidateImportCategoryNames(names []string) *errx.Error {
	_, _, xerr := importCategoryNames(names)
	return xerr
}

// importCategoryNames dedupes titles case-insensitively, returning the
// lowered titles in order and each one's first spelling.
func importCategoryNames(names []string) ([]string, map[string]string, *errx.Error) {
	wanted := make([]string, 0, len(names))
	seen := make(map[string]string, len(names)) // lowered -> original casing
	for _, raw := range names {
		title := strings.TrimSpace(raw)
		if title == "" {
			continue
		}
		if len(title) > 50 {
			return nil, nil, errx.New(errx.BadRequest,
				"label name "+strconv.Quote(title)+" is longer than 50 characters")
		}
		lower := strings.ToLower(title)
		if _, dup := seen[lower]; dup {
			continue
		}
		seen[lower] = title
		wanted = append(wanted, lower)
	}
	if len(wanted) > MaxImportCategoryNames {
		return nil, nil, errx.New(errx.BadRequest, fmt.Sprintf(
			"the categories column has %d distinct values; at most %d can be created in one import",
			len(wanted), MaxImportCategoryNames))
	}
	return wanted, seen, nil
}

func (r *contactRepository) ResolveCategoryNames(ctx context.Context, orgID, userID uuid.UUID, names []string) (map[string]uuid.UUID, *errx.Error) {
	out := make(map[string]uuid.UUID, len(names))
	wanted, seen, xerr := importCategoryNames(names)
	if xerr != nil {
		return nil, xerr
	}
	if len(wanted) == 0 {
		return out, nil
	}

	// Ordered, and the first match wins: the migration that made this registry
	// workspace-wide deliberately did not merge two members' identically named
	// categories, so a title can resolve to more than one row. Without an order
	// an import would file the same name under a different category run to run.
	rows, err := resultDB(ctx, r.DB).Query(ctx, `
		SELECT id, LOWER(title) FROM categories
		WHERE organization_id = $1 AND LOWER(title) = ANY($2::text[])
		ORDER BY "position" ASC, created_at ASC, id ASC
	`, orgID, wanted)
	if err != nil {
		db.CaptureError(err, "", nil, "ResolveCategoryNames query")
		return nil, errx.InternalError()
	}
	for rows.Next() {
		var id uuid.UUID
		var lower string
		if err := rows.Scan(&id, &lower); err != nil {
			rows.Close()
			db.CaptureError(err, "", nil, "ResolveCategoryNames scan")
			return nil, errx.InternalError()
		}
		if _, taken := out[lower]; !taken {
			out[lower] = id
		}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		db.CaptureError(err, "", nil, "ResolveCategoryNames rows")
		return nil, errx.InternalError()
	}

	missing := make([]string, 0, len(wanted))
	for _, lower := range wanted {
		if _, ok := out[lower]; !ok {
			missing = append(missing, lower)
		}
	}
	if len(missing) == 0 {
		return out, nil
	}

	// Positions continue after whatever the workspace already has, so the new
	// categories land at the end of the list instead of colliding.
	var nextPos int32
	if err := resultDB(ctx, r.DB).QueryRow(ctx,
		`SELECT COALESCE(MAX(position), -1) + 1 FROM categories WHERE organization_id = $1`,
		orgID).Scan(&nextPos); err != nil {
		db.CaptureError(err, "", nil, "ResolveCategoryNames position")
		return nil, errx.InternalError()
	}
	for _, lower := range missing {
		id := uuid.New()
		if _, err := resultDB(ctx, r.DB).Exec(ctx, `
			INSERT INTO categories (id, organization_id, user_id, title, color, position)
			VALUES ($1, $2, $3, $4, $5, $6)
		`, id, orgID, userID, seen[lower], defaultGroupColor(nextPos), nextPos); err != nil {
			db.CaptureError(err, "", nil, "ResolveCategoryNames insert")
			return nil, errx.InternalError()
		}
		out[lower] = id
		nextPos++
	}
	return out, nil
}

func (r *contactRepository) GetByEmailsAndUser(ctx context.Context, userID uuid.UUID, emails []string) (map[string]models.Contact, *errx.Error) {
	out := make(map[string]models.Contact, len(emails))
	if len(emails) == 0 {
		return out, nil
	}
	norm := make([]string, 0, len(emails))
	for _, e := range emails {
		e = strings.ToLower(strings.TrimSpace(e))
		if e == "" {
			continue
		}
		norm = append(norm, e)
	}
	if len(norm) == 0 {
		return out, nil
	}

	rows, err := resultDB(ctx, r.DB).Query(ctx, `
		SELECT id, first_name, last_name, email, company, phone, custom_fields, subscribed, updated_at, created_at
		FROM contacts
		WHERE user_id = $1 AND email <> '' AND LOWER(email) = ANY($2)
	`, userID, norm)
	if err != nil {
		db.CaptureError(err, "", nil, "GetByEmailsAndUser query")
		return nil, errx.InternalError()
	}
	defer rows.Close()
	for rows.Next() {
		var c models.Contact
		if err := rows.Scan(
			&c.ID, &c.FirstName, &c.LastName, &c.Email,
			&c.Company, &c.Phone, &c.CustomFields, &c.Subscribed,
			&c.UpdatedAt, &c.CreatedAt,
		); err != nil {
			db.CaptureError(err, "", nil, "GetByEmailsAndUser scan")
			return nil, errx.InternalError()
		}
		c.Campaigns = []models.MiniCampaign{}
		c.Categories = []models.MiniCategory{}
		out[strings.ToLower(c.Email)] = c
	}
	return out, nil
}

func (r *contactRepository) ImportLookup(ctx context.Context, orgID, userID uuid.UUID, emails []string) (map[string]uuid.UUID, map[string]bool, *errx.Error) {
	existing := make(map[string]uuid.UUID, len(emails))
	elsewhere := map[string]bool{}
	norm := make([]string, 0, len(emails))
	for _, e := range emails {
		if e = strings.ToLower(strings.TrimSpace(e)); e != "" {
			norm = append(norm, e)
		}
	}
	if len(norm) == 0 {
		return existing, elsewhere, nil
	}
	// The workspace's own contact wins; of two members' copies of one address
	// the importer's, then the oldest, so reruns resolve to the same row.
	query := `
		SELECT DISTINCT ON (LOWER(email)) LOWER(email), id, organization_id = $1
		FROM contacts
		WHERE email <> '' AND LOWER(email) = ANY($3::text[]) AND (organization_id = $1 OR user_id = $2)
		ORDER BY LOWER(email), (organization_id = $1) DESC, (user_id = $2) DESC, created_at ASC, id ASC`
	rows, err := resultDB(ctx, r.DB).Query(ctx, query, orgID, userID, norm)
	if err != nil {
		db.CaptureError(err, query, nil, "ImportLookup query")
		return nil, nil, errx.InternalError()
	}
	defer rows.Close()
	for rows.Next() {
		var addr string
		var id uuid.UUID
		var here bool
		if err := rows.Scan(&addr, &id, &here); err != nil {
			db.CaptureError(err, query, nil, "ImportLookup scan")
			return nil, nil, errx.InternalError()
		}
		if here {
			existing[addr] = id
		} else {
			elsewhere[addr] = true
		}
	}
	if err := rows.Err(); err != nil {
		db.CaptureError(err, query, nil, "ImportLookup rows")
		return nil, nil, errx.InternalError()
	}
	return existing, elsewhere, nil
}

// ContactImportUpdate is one imported row applied to an existing contact.
type ContactImportUpdate struct {
	ID       uuid.UUID
	Contact  models.AddContact
	Expected *ContactImportSnapshot
}

// ContactImportSnapshot guards an explicit enrichment of an existing contact.
type ContactImportSnapshot struct {
	ID        uuid.UUID
	Email     string
	UpdatedAt time.Time
}

func (r *contactRepository) ImportUpdate(ctx context.Context, orgID uuid.UUID, rows []ContactImportUpdate) ([]bool, *errx.Error) {
	found := make([]bool, len(rows))
	if len(rows) == 0 {
		return found, nil
	}
	socials := make([]contactSocialPatch, len(rows))
	batch := &pgx.Batch{}
	for i, row := range rows {
		c := row.Contact
		var expectedAt *time.Time
		var expectedEmail string
		if row.Expected != nil {
			if row.Expected.ID != row.ID || row.ID == uuid.Nil || row.Expected.UpdatedAt.IsZero() || row.Expected.Email == "" {
				return nil, errx.New(errx.BadRequest, "a current contact snapshot is required")
			}
			expectedAt, expectedEmail = &row.Expected.UpdatedAt, row.Expected.Email
		}
		fields := c.CustomFields
		if fields == nil {
			fields = map[string]string{}
		}
		social, xerr := parseContactSocial(c.Social, fields)
		if xerr != nil {
			return nil, xerr
		}
		socials[i] = social
		fields, xerr = normalizeCustomFields(fields)
		if xerr != nil {
			return nil, xerr
		}
		// The same bound Add holds a new contact to.
		if data, err := json.Marshal(c); err != nil {
			return nil, errx.ErrContactSerialize
		} else if len(data) > config.MaxContactSize {
			return nil, errx.ErrContactSize
		}
		v, xerr := verificationFromRequest(c.VerificationStatus, c.VerificationProvider)
		if xerr != nil {
			return nil, xerr
		}
		var vStatus, vSub, vReason, vProvider string
		if v != nil {
			vStatus, vSub, vReason, vProvider = v.Status, v.SubStatus, v.Reason, v.Provider
		}
		batch.Queue(`
			UPDATE contacts SET
			  first_name = COALESCE(NULLIF($3, ''), first_name),
			  last_name = COALESCE(NULLIF($4, ''), last_name),
			  company = COALESCE(NULLIF($5, ''), company),
			  phone = COALESCE(NULLIF($6, ''), phone),
			  custom_fields = custom_fields || $7::jsonb,
			  `+subscriptionAssignment(c.Subscribed)+`
			  verification_status = CASE WHEN $8::text <> '' THEN $8 ELSE verification_status END,
			  verification_sub_status = CASE WHEN $8::text <> '' THEN $9 ELSE verification_sub_status END,
			  verification_reason = CASE WHEN $8::text <> '' THEN $10 ELSE verification_reason END,
			  verification_provider = CASE WHEN $8::text <> '' THEN $11 ELSE verification_provider END,
			  verification_source = CASE WHEN $8::text <> '' THEN 'imported' ELSE verification_source END,
			  is_catch_all = CASE WHEN $8::text <> '' THEN ($9::text = 'catch_all') ELSE is_catch_all END,
			  verification_checked_at = CASE WHEN $8::text <> '' THEN NOW() ELSE verification_checked_at END,
			  updated_at = NOW()
			WHERE id = $1 AND organization_id = $2
			  AND ($12::timestamp IS NULL OR (updated_at = $12 AND email = $13))
			  AND ($12::timestamp IS NULL OR octet_length((COALESCE(custom_fields, '{}'::jsonb) || $7::jsonb)::text) <= $14)`,
			row.ID, orgID,
			strings.TrimSpace(c.FirstName), strings.TrimSpace(c.LastName),
			strings.TrimSpace(c.Company), strings.TrimSpace(c.Phone),
			fields,
			vStatus, vSub, vReason, vProvider,
			expectedAt, expectedEmail, config.MaxContactSize,
		)
	}

	tx, err := beginResultTx(ctx, r.DB)
	if err != nil {
		db.CaptureError(err, "", nil, "begin")
		return nil, errx.InternalError()
	}
	defer tx.Rollback(ctx)
	br := tx.SendBatch(ctx, batch)
	for i := range rows {
		tag, err := br.Exec()
		if err != nil {
			br.Close()
			db.CaptureError(err, "", nil, "ImportUpdate exec")
			return nil, errx.InternalError()
		}
		found[i] = tag.RowsAffected() > 0
	}
	if err := br.Close(); err != nil {
		db.CaptureError(err, "", nil, "ImportUpdate close")
		return nil, errx.InternalError()
	}
	for i, row := range rows {
		if !found[i] || socials[i].empty() {
			continue
		}
		if err := writeContactSocial(ctx, tx, orgID, row.ID, socials[i], true); err != nil {
			return nil, errx.InternalError()
		}
	}
	if err := tx.Commit(ctx); err != nil {
		db.CaptureError(err, "", nil, "ImportUpdate commit")
		return nil, errx.InternalError()
	}
	return found, nil
}

// ExportAll fetches every contact matching the given selection so it
// can be streamed out as CSV/XLSX/JSON. There is no pagination — the
// caller is expected to enforce max upstream (handler does).
//
// Three selection modes overlap with the search filter machinery:
//   - filters != nil  → reuse the SearchContacts WHERE-builder.
//   - contactIDs > 0  → constrain to just those rows.
//   - both nil/empty  → "every contact in the organization".
func (r *contactRepository) ExportAll(ctx context.Context, orgID string, filters *models.SearchContacts, contactIDs []string, max int) ([]models.Contact, *errx.Error) {
	if _, perr := uuid.Parse(orgID); perr != nil {
		return nil, errx.ErrUuid
	}
	if max <= 0 {
		max = models.MaxContactExportRows
	}

	// Fall back to "everyone" by walking Search in pages. Reuse Search
	// to keep WHERE-builder logic in one place: a divergent copy here
	// would drift away from production semantics as filters evolve.
	var search models.SearchContacts
	if filters != nil {
		search = *filters
	}
	// If a specific id list is provided, narrow further by pulling
	// directly. We still pass through Search so we get the same joined
	// categories/campaigns shape.
	idSet := make(map[uuid.UUID]struct{}, len(contactIDs))
	useIDFilter := false
	for _, raw := range contactIDs {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			continue
		}
		id, perr := uuid.Parse(raw)
		if perr != nil {
			return nil, errx.ErrUuid
		}
		idSet[id] = struct{}{}
		useIDFilter = true
	}

	out := make([]models.Contact, 0, 256)
	var cursor *paging.SortCursor
	pageSize := int32(500)
	for {
		page, xerr := r.Search(ctx, orgID, nil, cursor, search, pageSize)
		if xerr != nil {
			return nil, xerr
		}
		for _, c := range page.Data {
			if useIDFilter {
				if _, ok := idSet[c.ID]; !ok {
					continue
				}
			}
			out = append(out, c)
			if len(out) >= max {
				return out, nil
			}
		}
		if !page.Pagination.HasMore || page.Pagination.NextCursor == nil {
			break
		}
		// NextCursor is an opaque token; decode it back to the keyset boundary
		// the next Search call resumes from.
		next, derr := paging.DecodeSortCursor(*page.Pagination.NextCursor)
		if derr != nil || next == nil {
			break
		}
		cursor = next
	}
	return out, nil
}

// GetContactCount counts the organization's contacts, whoever created them.
func (r *contactRepository) GetContactCount(ctx context.Context, orgID uuid.UUID) (int, *errx.Error) {
	query := `SELECT COUNT(*) FROM contacts WHERE organization_id = $1`
	var count int
	err := resultDB(ctx, r.DB).QueryRow(ctx, query, orgID).Scan(&count)
	if err != nil {
		db.CaptureError(err, query, []any{orgID}, "queryrow")
		return 0, errx.InternalError()
	}
	return count, nil
}

// GetDetail loads the contact 360 payload: core fields + categories +
// campaigns + engagement counts + suppression. Single round-trip via a
// few separate queries (one main select + a couple of small aggregates)
// so the query plans stay simple and cheap to reason about.
//
// orgID is optional because not every caller has an org context (e.g.
// an API key scoped to a user without a selected org). When nil we
// skip the org-scoped joins (suppression, deliverability) and return
// zeros for those fields.
func (r *contactRepository) GetDetail(ctx context.Context, userID uuid.UUID, orgID *uuid.UUID, contactID uuid.UUID) (*models.ContactDetail, *errx.Error) {
	// 1. Core contact + categories + campaigns. Same shape as Search
	//    so the UI gets identical fields back.
	var detail models.ContactDetail
	var campaignsJSON, categoriesJSON []byte
	// Scope the contact row to the org so teammates can open each other's
	// contacts. Without an org (e.g. an API key with no selected org) fall
	// back to the legacy user scope. Campaigns and categories are org assets,
	// so their badge subselects follow the same scope (issues #187, #436).
	// $1 is the contact and $2 is whichever of the two scopes applies, so the
	// statement never carries a parameter nothing references (Postgres cannot
	// infer a type for one of those and rejects the whole query).
	rowScope, campScope, catScope := "c.user_id = $2", "cam.user_id = $2", "cat.user_id = $2"
	scopeArg := any(userID)
	if orgID != nil {
		rowScope, campScope, catScope = "c.organization_id = $2", "cam.organization_id = $2", "cat.organization_id = $2"
		scopeArg = *orgID
	}
	mainQuery := fmt.Sprintf(`
		SELECT
			c.id, c.first_name, c.last_name, c.email, c.company, c.phone,
			c.custom_fields, c.subscribed, c.updated_at, c.created_at,
			c.source, c.source_detail, c.first_seen_at,
			COALESCE(
				(
					SELECT json_agg(json_build_object('id', cam.id, 'name', cam.name))
					FROM   campaign_leads cl
					JOIN   campaigns cam ON cam.id = cl.campaign_id
					WHERE  cl.contact_id = c.id AND %s
				), '[]'::json
			) AS campaigns,
			COALESCE(
				(
					SELECT json_agg(json_build_object('id', cat.id, 'title', cat.title, 'color', cat.color) ORDER BY cat.position ASC, cat.title ASC)
					FROM   contact_categories cc
					JOIN   categories cat ON cat.id = cc.category_id
					WHERE  cc.contact_id = c.id AND %s
				), '[]'::json
			) AS categories
		FROM contacts c
		WHERE c.id = $1 AND %s
	`, campScope, catScope, rowScope)
	mainArgs := []any{contactID, scopeArg}
	err := resultDB(ctx, r.DB).QueryRow(ctx, mainQuery, mainArgs...).Scan(
		&detail.ID, &detail.FirstName, &detail.LastName, &detail.Email,
		&detail.Company, &detail.Phone, &detail.CustomFields, &detail.Subscribed,
		&detail.UpdatedAt, &detail.CreatedAt,
		&detail.Source, &detail.SourceDetail, &detail.FirstSeenAt,
		&campaignsJSON, &categoriesJSON,
	)
	if err != nil {
		if err == pgx.ErrNoRows {
			return nil, errx.ErrNotFound
		}
		db.CaptureError(err, mainQuery, mainArgs, "GetDetail main")
		return nil, errx.InternalError()
	}
	if detail.CustomFields == nil {
		detail.CustomFields = map[string]string{}
	}
	attachContactSocial(ctx, resultDB(ctx, r.DB), orgID, []*models.Contact{&detail.Contact})
	detail.Campaigns = []models.MiniCampaign{}
	if len(campaignsJSON) > 0 {
		var raw []struct {
			ID   string `json:"id"`
			Name string `json:"name"`
		}
		if err := json.Unmarshal(campaignsJSON, &raw); err != nil {
			errs.CaptureException(err)
			return nil, errx.InternalError()
		}
		detail.Campaigns = make([]models.MiniCampaign, len(raw))
		for i, m := range raw {
			detail.Campaigns[i] = models.MiniCampaign{ID: m.ID, Name: m.Name}
		}
	}
	detail.Categories = []models.MiniCategory{}
	if len(categoriesJSON) > 0 {
		if err := json.Unmarshal(categoriesJSON, &detail.Categories); err != nil {
			errs.CaptureException(err)
			return nil, errx.InternalError()
		}
	}

	// 2. Engagement aggregates. campaign_contact_progress is the canonical
	//    sent/opened/clicked/replied/bounced ledger keyed by (campaign,
	//    contact, sequence). Counts come from non-null timestamp columns,
	//    "last X" comes from MAX() of each. Opens count people only: a machine
	//    open is a delivery signal, not engagement, here as in analytics.
	engQuery := `
		SELECT
			COUNT(*) FILTER (WHERE sent_at    IS NOT NULL AND ` + progressIsEmailStep("p") + `) AS sent,
			COUNT(*) FILTER (WHERE opened_at  IS NOT NULL AND NOT opened_machine) AS opened,
			COUNT(*) FILTER (WHERE clicked_at IS NOT NULL) AS clicked,
			COUNT(*) FILTER (WHERE replied_at IS NOT NULL) AS replied,
			COUNT(*) FILTER (WHERE bounced_at IS NOT NULL) AS bounced,
			MAX(sent_at) FILTER (WHERE ` + progressIsEmailStep("p") + `), MAX(opened_at) FILTER (WHERE NOT opened_machine), MAX(clicked_at), MAX(replied_at), MAX(bounced_at)
		FROM campaign_contact_progress p
		WHERE contact_id = $1
	`
	if err := resultDB(ctx, r.DB).QueryRow(ctx, engQuery, contactID).Scan(
		&detail.Engagement.TotalSent, &detail.Engagement.TotalOpened,
		&detail.Engagement.TotalClicked, &detail.Engagement.TotalReplied,
		&detail.Engagement.TotalBounced,
		&detail.Engagement.LastSentAt, &detail.Engagement.LastOpenedAt,
		&detail.Engagement.LastClickedAt, &detail.Engagement.LastRepliedAt,
		&detail.Engagement.LastBouncedAt,
	); err != nil {
		db.CaptureError(err, engQuery, []any{contactID}, "GetDetail engagement")
		return nil, errx.InternalError()
	}

	// 3. Org-scoped extras. Only run when we have an org id.
	if orgID != nil {
		// How the contact reads: a person's opens grouped by client and
		// device. Opens with nothing known about them are left out.
		readsQuery := `
			SELECT o.client, o.client_type, o.device_hidden, o.device_type, o.os, o.browser,
			       COUNT(*), MAX(o.opened_at)
			FROM email_opens o
			JOIN campaigns cam ON cam.id = o.campaign_id
			WHERE o.contact_id = $1 AND cam.organization_id = $2 AND NOT o.machine
			  AND (o.client <> '' OR o.device_hidden OR o.device_type <> '')
			GROUP BY 1, 2, 3, 4, 5, 6
			ORDER BY MAX(o.opened_at) DESC
			LIMIT 4
		`
		rrows, qerr := resultDB(ctx, r.DB).Query(ctx, readsQuery, contactID, *orgID)
		if qerr != nil {
			db.CaptureError(qerr, readsQuery, []any{contactID, *orgID}, "GetDetail reads on")
			return nil, errx.InternalError()
		}
		for rrows.Next() {
			var ro models.ContactReadingOrigin
			if err := rrows.Scan(&ro.Client, &ro.ClientType, &ro.DeviceHidden, &ro.DeviceType, &ro.OS, &ro.Browser,
				&ro.Opens, &ro.LastOpenedAt); err != nil {
				rrows.Close()
				db.CaptureError(err, "", nil, "GetDetail reads on scan")
				return nil, errx.InternalError()
			}
			detail.Engagement.ReadsOn = append(detail.Engagement.ReadsOn, ro)
		}
		rrows.Close()
		if rerr := rrows.Err(); rerr != nil {
			db.CaptureError(rerr, readsQuery, nil, "GetDetail reads on rows")
			return nil, errx.InternalError()
		}

		// Complaints don't live in campaign_contact_progress — they
		// arrive via deliverability_events. Count rows of type
		// "complaint" pointing at this contact (either by contact_id
		// or by recipient_email fallback for older rows).
		complaintQuery := `
			SELECT COUNT(*)
			FROM deliverability_events
			WHERE organization_id = $1
			  AND event_type = 'complaint'
			  AND (contact_id = $2 OR LOWER(recipient_email) = LOWER($3))
		`
		if err := resultDB(ctx, r.DB).QueryRow(ctx, complaintQuery, *orgID, contactID, detail.Email).Scan(
			&detail.Engagement.TotalComplained,
		); err != nil {
			db.CaptureError(err, complaintQuery, []any{*orgID, contactID, detail.Email}, "GetDetail complaints")
			return nil, errx.InternalError()
		}

		// Suppression: the contact's own address row wins over a row for its
		// whole domain, so the card names the entry that actually blocks mail.
		suppQuery := `
			SELECT id, kind, email, reason, source, expires_at, created_at
			FROM suppressed_recipients
			WHERE organization_id = $1
			  AND (expires_at IS NULL OR expires_at > NOW())
			  AND ((kind = 'email' AND email = LOWER($2))
			    OR (kind = 'domain' AND email = split_part(LOWER($2), '@', 2)))
			ORDER BY (kind = 'email') DESC
			LIMIT 1
		`
		var s models.ContactSuppression
		err := resultDB(ctx, r.DB).QueryRow(ctx, suppQuery, *orgID, detail.Email).Scan(
			&s.ID, &s.Kind, &s.Value, &s.Reason, &s.Source, &s.ExpiresAt, &s.CreatedAt,
		)
		switch {
		case err == nil:
			detail.Suppression = &s
		case err == pgx.ErrNoRows:
			// not suppressed; leave nil
		default:
			db.CaptureError(err, suppQuery, []any{*orgID, detail.Email}, "GetDetail suppression")
			return nil, errx.InternalError()
		}
	}

	return &detail, nil
}

// ListSentEmails returns one row per task we sent (or attempted to
// send) to the contact, ordered by sent time DESC. Uses keyset
// pagination on (created_at, task_id) so we can scroll through the
// full history without blowing up offset.
//
// We deliberately scope by the owning organization via the campaign join —
// this keeps multi-tenant safety even though the tasks table itself has no
// organization_id column. It was the campaign's user_id until the rest of the
// contact 360 moved to org scope, which both showed one member their own sends
// only and, for someone in two workspaces, mixed the other one's in.
//
// opened_at is a person's open, as it is in campaign analytics and the
// contact's engagement summary: a fetch by a mail client's prefetch or a
// security gateway is reported separately as machine_opened_at, so this list
// never claims a recipient read mail they never opened (issue #392).
func (r *contactRepository) ListSentEmails(ctx context.Context, orgID, contactID uuid.UUID, limit int, beforeSentAt *time.Time, beforeTaskID *uuid.UUID) (*models.ContactSentEmailsResult, *errx.Error) {
	if limit <= 0 || limit > 200 {
		limit = 50
	}

	args := []any{orgID, contactID}
	cursorClause := ""
	if beforeSentAt != nil && beforeTaskID != nil {
		cursorClause = "AND (t.created_at, t.id) < ($3, $4)"
		args = append(args, *beforeSentAt, *beforeTaskID)
	}
	args = append(args, limit+1)

	query := fmt.Sprintf(`
		SELECT
			t.id, t.status::text, t.message_id, t.created_at,
			ea.id, ea.email, ea.name,
			cam.id, cam.name,
			seq.id, seq.name,
			COALESCE(ct.subject, et.subject, seq.subject, '') AS subject,
			CASE WHEN ccp.opened_machine THEN NULL ELSE ccp.opened_at END AS opened_at,
			CASE WHEN ccp.opened_machine THEN ccp.opened_at END AS machine_opened_at,
			ccp.clicked_at, ccp.replied_at, ccp.bounced_at
		FROM tasks t
		JOIN campaign_tasks ct ON ct.task_id = t.id
		LEFT JOIN email_accounts ea ON ea.id = t.email_account_id
		LEFT JOIN campaigns cam     ON cam.id = ct.campaign_id
		LEFT JOIN sequences seq     ON seq.id = ct.sequence_id
		LEFT JOIN email_tasks et    ON et.task_id = t.id
		LEFT JOIN campaign_contact_progress ccp
			   ON ccp.campaign_id = ct.campaign_id
			  AND ccp.contact_id  = ct.contact_id
			  AND ccp.sequence_id = ct.sequence_id
		WHERE ct.contact_id = $2
		  AND cam.organization_id = $1
		  %s
		ORDER BY t.created_at DESC, t.id DESC
		LIMIT $%d
	`, cursorClause, len(args))

	rows, err := resultDB(ctx, r.DB).Query(ctx, query, args...)
	if err != nil {
		db.CaptureError(err, query, args, "ListSentEmails")
		return nil, errx.InternalError()
	}
	defer rows.Close()

	out := make([]models.ContactSentEmail, 0, limit)
	for rows.Next() {
		var e models.ContactSentEmail
		if err := rows.Scan(
			&e.TaskID, &e.Status, &e.MessageID, &e.SentAt,
			&e.EmailAccountID, &e.EmailAccountEmail, &e.EmailAccountName,
			&e.CampaignID, &e.CampaignName,
			&e.SequenceID, &e.SequenceName,
			&e.Subject,
			&e.OpenedAt, &e.MachineOpenedAt, &e.ClickedAt, &e.RepliedAt, &e.BouncedAt,
		); err != nil {
			db.CaptureError(err, "", nil, "ListSentEmails scan")
			return nil, errx.InternalError()
		}
		out = append(out, e)
	}

	hasMore := false
	var nextCursor *string
	if len(out) > limit {
		hasMore = true
		// The last row returned: the next page starts strictly below it.
		nextCursor = paging.EncodeUUID(out[limit-1].TaskID)
		out = out[:limit]
	}

	return &models.ContactSentEmailsResult{
		Data: out,
		Pagination: models.Pagination{
			NextCursor: nextCursor,
			HasMore:    hasMore,
		},
	}, nil
}

// timelineKeyset is the predicate that pages one source of the contact
// timeline: rows whose (time, source rank, id) tuple sorts strictly before
// the cursor, which the query receives as three consecutive parameters
// starting at $first. Every source uses it so SQL and the merged sort agree.
func timelineKeyset(atCol string, source models.ContactTimelineSource, idCol string, first int) string {
	return fmt.Sprintf("(%s, %d, %s) < ($%d::timestamptz, $%d::int, $%d::uuid)",
		atCol, source, idCol, first, first+1, first+2)
}

// timelineCampaignScope keeps contact and tenant checks together for campaign-backed events.
func timelineCampaignScope(alias string) string {
	return alias + ".contact_id = $1 AND cam.organization_id = $2"
}

// ListTimeline merges per-contact events from several source tables
// into a single, reverse-chronological feed.
//
// Sources:
//   - campaign_contact_progress       → sent / opened / clicked / replied / bounced
//   - email_link_clicks, email_opens  → per-event clicks and opens
//   - reply_intents                   → received replies (with intent classification)
//   - deliverability_events           → bounce / complaint
//   - suppressed_recipients           → suppression added
//   - contact_notes                   → CRM notes
//   - meeting_bookings                → meetings
//   - contact_activities              → creation and campaign / category membership
//   - website_page_hits               → page views from the tracking snippet
//
// We pull one row past the page from each source, newest first, then
// merge-sort in Go. This avoids a 10-way UNION with matching column lists
// (each source has a different shape), and the per-source limit caps the
// read at roughly 10*limit rows. The lookahead row is what makes has_more
// right when a single source fills the page on its own.
//
// The feed is ordered by (at, source, id) and a page resumes strictly after
// the cursor on that tuple, so two events at the same instant, from the
// same table or different ones, land on one side of a page boundary or the
// other and are never skipped or repeated. A nil cursor is the first page.
func (r *contactRepository) ListTimeline(ctx context.Context, orgID, contactID uuid.UUID, limit int, cursor *models.ContactTimelineKey) (*models.ContactTimelineResult, *errx.Error) {
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	fetch := limit + 1

	// We resolve the contact's email up front because some org-scoped
	// joins (suppression, deliverability fallback, reply_intents) key
	// off email rather than contact_id.
	var contactEmail string
	if err := resultDB(ctx, r.DB).QueryRow(ctx,
		`SELECT email FROM contacts WHERE id = $1 AND organization_id = $2`,
		contactID, orgID,
	).Scan(&contactEmail); err != nil {
		if err == pgx.ErrNoRows {
			return nil, errx.ErrNotFound
		}
		db.CaptureError(err, "", nil, "ListTimeline contact email")
		return nil, errx.InternalError()
	}

	// The position the page resumes after. The first page starts a minute
	// in the future at the lowest rank, which admits every event the same
	// way a real cursor would, so every query passes the same predicate.
	after := models.ContactTimelineKey{At: time.Now().Add(time.Minute)}
	if cursor != nil {
		after = *cursor
	}
	afterSource := int(after.Source)

	events := make([]models.ContactTimelineEvent, 0, limit*2)

	// 1. Engagement stamps from campaign_contact_progress, unnested to one
	//    row per stamp so the limit and the cursor apply to events, not to
	//    leads: a lead whose newest stamp is past the cursor must not push
	//    an older lead's eligible stamp off the page. The coarse opened and
	//    clicked stamps are emitted only when no logged open or click stands
	//    for them (a stamp written before per-event logging); otherwise
	//    sources 9 and 10 carry the event with its origin. A logged event
	//    represents the stamp when it landed within a minute of it, the
	//    stamp being written as the event is logged.
	progressQuery := fmt.Sprintf(`
		SELECT
			ev.source, ev.at, ccp.sequence_id, ccp.opened_machine,
			cam.id, cam.name,
			seq.id, seq.name,
			CASE WHEN ev.source = %[1]d THEN ea.subject ELSE COALESCE(ea.subject, seq.subject) END,
			ea.id, ea.email, ea.name, ea.task_id
		FROM campaign_contact_progress ccp
		JOIN campaigns cam ON cam.id = ccp.campaign_id
		JOIN sequences seq ON seq.id = ccp.sequence_id
		CROSS JOIN LATERAL (VALUES
			(%[1]d, ccp.sent_at),
			(%[2]d, ccp.opened_at),
			(%[3]d, ccp.clicked_at),
			(%[4]d, ccp.replied_at),
			(%[5]d, ccp.bounced_at)
		) AS ev(source, at)
		LEFT JOIN LATERAL (
			SELECT ea.id, ea.email, ea.name, t.id AS task_id, ct.subject, count(*) OVER () AS matches
			FROM   tasks t
			JOIN   campaign_tasks ct ON ct.task_id = t.id
			JOIN   email_accounts ea ON ea.id = t.email_account_id AND ea.organization_id = cam.organization_id
			WHERE  ct.campaign_id = ccp.campaign_id
			  AND  ct.contact_id  = ccp.contact_id
			  AND  ct.sequence_id = ccp.sequence_id
			  AND  t.task_type = 'campaign'
			-- Before dispatch reservations, only a single confirmed send identifies the step.
			  AND (t.id = ccp.dispatch_task_id OR
			       (ccp.dispatch_task_id IS NULL AND t.message_id <> '' AND `+completedSendTaskSQL("t")+`))
			LIMIT  1
		) ea ON ea.matches = 1
		WHERE `+timelineCampaignScope("ccp")+`
		  AND ev.at IS NOT NULL
		  AND (ev.at, ev.source, ccp.sequence_id) < ($3::timestamptz, $4::int, $5::uuid)
		  AND NOT (ev.source = %[2]d AND EXISTS (
				SELECT 1 FROM email_opens o
				WHERE o.campaign_id = ccp.campaign_id AND o.contact_id = ccp.contact_id AND o.sequence_id = ccp.sequence_id
				  AND o.opened_at BETWEEN ccp.opened_at - INTERVAL '1 minute' AND ccp.opened_at + INTERVAL '1 minute'
		  ))
		  AND NOT (ev.source = %[3]d AND EXISTS (
				SELECT 1 FROM email_link_clicks lc
				WHERE lc.campaign_id = ccp.campaign_id AND lc.contact_id = ccp.contact_id AND lc.sequence_id = ccp.sequence_id
				  AND lc.clicked_at BETWEEN ccp.clicked_at - INTERVAL '1 minute' AND ccp.clicked_at + INTERVAL '1 minute'
		  ))
		ORDER BY ev.at DESC, ev.source DESC, ccp.sequence_id DESC
		LIMIT $6
	`,
		models.TimelineSourceProgressSent,
		models.TimelineSourceProgressOpened,
		models.TimelineSourceProgressClicked,
		models.TimelineSourceProgressReplied,
		models.TimelineSourceProgressBounced,
	)
	prows, err := resultDB(ctx, r.DB).Query(ctx, progressQuery, contactID, orgID, after.At, afterSource, after.ID, fetch)
	if err != nil {
		db.CaptureError(err, progressQuery, []any{contactID, orgID, after.At, afterSource, after.ID, fetch}, "ListTimeline progress")
		return nil, errx.InternalError()
	}
	for prows.Next() {
		var source int
		var at time.Time
		var seqKey uuid.UUID
		var openedMachine bool
		var campID, seqID, eaID, taskID *uuid.UUID
		var campName, seqName, seqSubject, eaEmail, eaName *string
		if err := prows.Scan(
			&source, &at, &seqKey, &openedMachine,
			&campID, &campName,
			&seqID, &seqName, &seqSubject,
			&eaID, &eaEmail, &eaName, &taskID,
		); err != nil {
			prows.Close()
			db.CaptureError(err, "", nil, "ListTimeline progress scan")
			return nil, errx.InternalError()
		}
		ev := models.ContactTimelineEvent{
			At:                at,
			Key:               models.ContactTimelineKey{At: at, Source: models.ContactTimelineSource(source), ID: seqKey},
			EmailAccountID:    eaID,
			EmailAccountEmail: eaEmail,
			EmailAccountName:  eaName,
			CampaignID:        campID,
			CampaignName:      campName,
			SequenceID:        seqID,
			SequenceName:      seqName,
		}
		if seqSubject != nil && *seqSubject != "" {
			ev.Subject = seqSubject
		}
		switch ev.Key.Source {
		case models.TimelineSourceProgressSent:
			ev.Type = models.TimelineEmailSent
			ev.TaskID = taskID
		case models.TimelineSourceProgressOpened:
			ev.Type = models.TimelineEmailOpened
			machine := openedMachine
			ev.Machine = &machine
		case models.TimelineSourceProgressClicked:
			ev.Type = models.TimelineEmailClicked
		case models.TimelineSourceProgressReplied:
			ev.Type = models.TimelineEmailReplied
		case models.TimelineSourceProgressBounced:
			ev.Type = models.TimelineEmailBounced
		default:
			continue
		}
		events = append(events, ev)
	}
	prows.Close()
	if err := prows.Err(); err != nil {
		db.CaptureError(err, progressQuery, nil, "ListTimeline progress rows")
		return nil, errx.InternalError()
	}

	// 9. Per-link clicks: which link, where it went, and whether a person or
	//    a scanner clicked it. Same campaign scope as the progress feed.
	clickQuery := `
		SELECT lc.id, lc.task_id, lc.clicked_at, lc.destination, lc.label, lc.user_agent, lc.machine, lc.machine_reason,
		       lc.client, lc.device_type, lc.os, lc.browser, lc.browser_version, lc.country_code, lc.region, lc.city,
		       lc.client_type, lc.device_hidden,
		       cam.id, cam.name,
		       seq.id, seq.name, seq.subject,
		       ea.id, ea.email, ea.name
		FROM email_link_clicks lc
		JOIN campaigns cam ON cam.id = lc.campaign_id
		JOIN sequences seq ON seq.id = lc.sequence_id
		LEFT JOIN LATERAL (
			SELECT ea.id, ea.email, ea.name
			FROM   tasks t
			JOIN   email_accounts ea ON ea.id = t.email_account_id
			WHERE  t.id = lc.task_id
		) ea ON TRUE
		WHERE ` + timelineCampaignScope("lc") + `
		  AND ` + timelineKeyset("lc.clicked_at", models.TimelineSourceLinkClick, "lc.id", 3) + `
		ORDER BY lc.clicked_at DESC, lc.id DESC
		LIMIT $6
	`
	crows, err := resultDB(ctx, r.DB).Query(ctx, clickQuery, contactID, orgID, after.At, afterSource, after.ID, fetch)
	if err != nil {
		db.CaptureError(err, clickQuery, []any{contactID, orgID, after.At, afterSource, after.ID, fetch}, "ListTimeline link clicks")
		return nil, errx.InternalError()
	}
	for crows.Next() {
		var link models.ContactLinkClick
		var origin models.EngagementOrigin
		var taskID uuid.UUID
		var at time.Time
		var machine bool
		var reason string
		var campID, seqID, eaID *uuid.UUID
		var campName, seqName, seqSubject, eaEmail, eaName *string
		if err := crows.Scan(
			&link.ID, &taskID, &at, &link.URL, &link.Label, &link.UserAgent, &machine, &reason,
			&origin.Client, &origin.DeviceType, &origin.OS, &origin.Browser, &origin.BrowserVersion,
			&origin.CountryCode, &origin.Region, &origin.City,
			&origin.ClientType, &origin.DeviceHidden,
			&campID, &campName,
			&seqID, &seqName, &seqSubject,
			&eaID, &eaEmail, &eaName,
		); err != nil {
			crows.Close()
			db.CaptureError(err, "", nil, "ListTimeline link clicks scan")
			return nil, errx.InternalError()
		}
		fillUTM(&link)
		ev := models.ContactTimelineEvent{
			Type:              models.TimelineEmailClicked,
			At:                at,
			Key:               models.ContactTimelineKey{At: at, Source: models.TimelineSourceLinkClick, ID: link.ID},
			EmailAccountID:    eaID,
			EmailAccountEmail: eaEmail,
			EmailAccountName:  eaName,
			CampaignID:        campID,
			CampaignName:      campName,
			SequenceID:        seqID,
			SequenceName:      seqName,
			Machine:           &machine,
			Link:              &link,
			TaskID:            &taskID,
		}
		if !origin.Empty() {
			o := origin
			ev.Origin = &o
		}
		if seqSubject != nil && *seqSubject != "" {
			ev.Subject = seqSubject
		}
		if reason != "" {
			r := reason
			ev.MachineReason = &r
		}
		events = append(events, ev)
	}
	crows.Close()
	if err := crows.Err(); err != nil {
		db.CaptureError(err, clickQuery, nil, "ListTimeline link clicks rows")
		return nil, errx.InternalError()
	}

	// 10. Per-event opens: each one with what it came from, machine ones
	//     labelled. Same campaign scope as the progress feed.
	openQuery := `
		SELECT o.id, o.task_id, o.opened_at, o.user_agent, o.machine, o.machine_reason,
		       o.client, o.device_type, o.os, o.browser, o.browser_version, o.country_code, o.region, o.city,
		       o.client_type, o.device_hidden,
		       cam.id, cam.name,
		       seq.id, seq.name, seq.subject,
		       ea.id, ea.email, ea.name
		FROM email_opens o
		JOIN campaigns cam ON cam.id = o.campaign_id
		JOIN sequences seq ON seq.id = o.sequence_id
		LEFT JOIN LATERAL (
			SELECT ea.id, ea.email, ea.name
			FROM   tasks t
			JOIN   email_accounts ea ON ea.id = t.email_account_id
			WHERE  t.id = o.task_id
		) ea ON TRUE
		WHERE ` + timelineCampaignScope("o") + `
		  AND ` + timelineKeyset("o.opened_at", models.TimelineSourceOpen, "o.id", 3) + `
		ORDER BY o.opened_at DESC, o.id DESC
		LIMIT $6
	`
	orows, err := resultDB(ctx, r.DB).Query(ctx, openQuery, contactID, orgID, after.At, afterSource, after.ID, fetch)
	if err != nil {
		db.CaptureError(err, openQuery, []any{contactID, orgID, after.At, afterSource, after.ID, fetch}, "ListTimeline opens")
		return nil, errx.InternalError()
	}
	for orows.Next() {
		var id, taskID uuid.UUID
		var origin models.EngagementOrigin
		var at time.Time
		var machine bool
		var reason, userAgent string
		var campID, seqID, eaID *uuid.UUID
		var campName, seqName, seqSubject, eaEmail, eaName *string
		if err := orows.Scan(
			&id, &taskID, &at, &userAgent, &machine, &reason,
			&origin.Client, &origin.DeviceType, &origin.OS, &origin.Browser, &origin.BrowserVersion,
			&origin.CountryCode, &origin.Region, &origin.City,
			&origin.ClientType, &origin.DeviceHidden,
			&campID, &campName,
			&seqID, &seqName, &seqSubject,
			&eaID, &eaEmail, &eaName,
		); err != nil {
			orows.Close()
			db.CaptureError(err, "", nil, "ListTimeline opens scan")
			return nil, errx.InternalError()
		}
		ev := models.ContactTimelineEvent{
			Type:              models.TimelineEmailOpened,
			At:                at,
			Key:               models.ContactTimelineKey{At: at, Source: models.TimelineSourceOpen, ID: id},
			EmailAccountID:    eaID,
			EmailAccountEmail: eaEmail,
			EmailAccountName:  eaName,
			CampaignID:        campID,
			CampaignName:      campName,
			SequenceID:        seqID,
			SequenceName:      seqName,
			Machine:           &machine,
			TaskID:            &taskID,
		}
		if !origin.Empty() {
			o := origin
			ev.Origin = &o
		}
		if seqSubject != nil && *seqSubject != "" {
			ev.Subject = seqSubject
		}
		if reason != "" {
			r := reason
			ev.MachineReason = &r
		}
		events = append(events, ev)
	}
	orows.Close()
	if err := orows.Err(); err != nil {
		db.CaptureError(err, openQuery, nil, "ListTimeline opens rows")
		return nil, errx.InternalError()
	}

	// 2. Reply intents (inbound replies with classification).
	replyQuery := `
			SELECT ri.id, ri.created_at, ri.intent, ri.campaign_id, cam.name, ri.task_id
			FROM reply_intents ri
			LEFT JOIN campaigns cam ON cam.id = ri.campaign_id
			WHERE ri.organization_id = $1
			  AND LOWER(ri.contact_email) = LOWER($2)
			  AND ` + timelineKeyset("ri.created_at", models.TimelineSourceReplyIntent, "ri.id", 3) + `
			ORDER BY ri.created_at DESC, ri.id DESC
			LIMIT $6
		`
	rrows, err := resultDB(ctx, r.DB).Query(ctx, replyQuery, orgID, contactEmail, after.At, afterSource, after.ID, fetch)
	if err != nil {
		db.CaptureError(err, replyQuery, nil, "ListTimeline replies")
		return nil, errx.InternalError()
	}
	for rrows.Next() {
		var ev models.ContactTimelineEvent
		var id uuid.UUID
		var intent string
		if err := rrows.Scan(&id, &ev.At, &intent, &ev.CampaignID, &ev.CampaignName, &ev.TaskID); err != nil {
			rrows.Close()
			db.CaptureError(err, "", nil, "ListTimeline replies scan")
			return nil, errx.InternalError()
		}
		ev.Type = models.TimelineReplyReceived
		ev.Key = models.ContactTimelineKey{At: ev.At, Source: models.TimelineSourceReplyIntent, ID: id}
		ev.Intent = &intent
		events = append(events, ev)
	}
	rrows.Close()
	if err := rrows.Err(); err != nil {
		db.CaptureError(err, replyQuery, nil, "ListTimeline replies rows")
		return nil, errx.InternalError()
	}

	// 3. Deliverability events (bounce / complaint / unsubscribe).
	delivQuery := `
			SELECT de.id, de.created_at, de.event_type, de.provider, de.reason,
			       de.campaign_id, cam.name, de.task_id, de.metadata->>'bounce_cause'
			FROM deliverability_events de
			LEFT JOIN campaigns cam ON cam.id = de.campaign_id
			WHERE de.organization_id = $1
			  AND (de.contact_id = $2 OR LOWER(de.recipient_email) = LOWER($3))
			  AND ` + timelineKeyset("de.created_at", models.TimelineSourceDeliverability, "de.id", 4) + `
			ORDER BY de.created_at DESC, de.id DESC
			LIMIT $7
		`
	drows, err := resultDB(ctx, r.DB).Query(ctx, delivQuery, orgID, contactID, contactEmail, after.At, afterSource, after.ID, fetch)
	if err != nil {
		db.CaptureError(err, delivQuery, nil, "ListTimeline deliv")
		return nil, errx.InternalError()
	}
	for drows.Next() {
		var ev models.ContactTimelineEvent
		var id uuid.UUID
		var eventType, provider, reason string
		var bounceCause *string
		if err := drows.Scan(&id, &ev.At, &eventType, &provider, &reason, &ev.CampaignID, &ev.CampaignName, &ev.TaskID, &bounceCause); err != nil {
			drows.Close()
			db.CaptureError(err, "", nil, "ListTimeline deliv scan")
			return nil, errx.InternalError()
		}
		ev.Type = models.TimelineDeliverability
		ev.Key = models.ContactTimelineKey{At: ev.At, Source: models.TimelineSourceDeliverability, ID: id}
		ev.Source = &eventType
		ev.Provider = &provider
		if reason != "" {
			ev.Reason = &reason
		}
		if eventType == string(models.DeliverabilityEventBounce) && bounceCause != nil && *bounceCause != "" {
			ev.BounceCause = bounceCause
		}
		events = append(events, ev)
	}
	drows.Close()
	if err := drows.Err(); err != nil {
		db.CaptureError(err, delivQuery, nil, "ListTimeline deliv rows")
		return nil, errx.InternalError()
	}

	// 4. Suppression: one event per matching entry (the address itself
	//    and its domain), at create time. Later updates are the same event.
	suppQuery := `
			SELECT id, created_at, reason, source
			FROM suppressed_recipients
			WHERE organization_id = $1
			  AND ((kind = 'email' AND email = LOWER($2))
			    OR (kind = 'domain' AND email = split_part(LOWER($2), '@', 2)))
			  AND ` + timelineKeyset("created_at", models.TimelineSourceSuppression, "id", 3) + `
			ORDER BY created_at DESC, id DESC
			LIMIT $6
		`
	srows, err := resultDB(ctx, r.DB).Query(ctx, suppQuery, orgID, contactEmail, after.At, afterSource, after.ID, fetch)
	if err != nil {
		db.CaptureError(err, suppQuery, nil, "ListTimeline suppression")
		return nil, errx.InternalError()
	}
	for srows.Next() {
		var id uuid.UUID
		var sAt time.Time
		var sReason, sSource string
		if err := srows.Scan(&id, &sAt, &sReason, &sSource); err != nil {
			srows.Close()
			db.CaptureError(err, "", nil, "ListTimeline suppression scan")
			return nil, errx.InternalError()
		}
		ev := models.ContactTimelineEvent{
			Type:   models.TimelineSuppressed,
			At:     sAt,
			Key:    models.ContactTimelineKey{At: sAt, Source: models.TimelineSourceSuppression, ID: id},
			Source: &sSource,
		}
		if sReason != "" {
			ev.Reason = &sReason
		}
		events = append(events, ev)
	}
	srows.Close()
	if err := srows.Err(); err != nil {
		db.CaptureError(err, suppQuery, nil, "ListTimeline suppression rows")
		return nil, errx.InternalError()
	}

	// 5. Notes.
	notesQuery := `
			SELECT id, created_at, user_id, content
			FROM contact_notes
			WHERE contact_id = $1
			  AND organization_id = $2
			  AND ` + timelineKeyset("created_at", models.TimelineSourceNote, "id", 3) + `
			ORDER BY created_at DESC, id DESC
			LIMIT $6
		`
	nrows, err := resultDB(ctx, r.DB).Query(ctx, notesQuery, contactID, orgID, after.At, afterSource, after.ID, fetch)
	if err != nil {
		db.CaptureError(err, notesQuery, nil, "ListTimeline notes")
		return nil, errx.InternalError()
	}
	for nrows.Next() {
		var ev models.ContactTimelineEvent
		var id, uid uuid.UUID
		var content string
		if err := nrows.Scan(&id, &ev.At, &uid, &content); err != nil {
			nrows.Close()
			db.CaptureError(err, "", nil, "ListTimeline notes scan")
			return nil, errx.InternalError()
		}
		ev.Type = models.TimelineNote
		ev.Key = models.ContactTimelineKey{At: ev.At, Source: models.TimelineSourceNote, ID: id}
		ev.UserID = &uid
		ev.Content = &content
		events = append(events, ev)
	}
	nrows.Close()
	if err := nrows.Err(); err != nil {
		db.CaptureError(err, notesQuery, nil, "ListTimeline notes rows")
		return nil, errx.InternalError()
	}

	// 6. Meetings booked through a connected scheduling provider. The event
	//    time is when the booking arrived; scheduled_for carries the call
	//    window so the UI can render "Meeting on <date>".
	meetingQuery := `
			SELECT id, created_at, status, source, event_name, scheduled_for, join_url, canceled_reason
			FROM meeting_bookings
			WHERE contact_id = $1
			  AND organization_id = $2
			  AND ` + timelineKeyset("created_at", models.TimelineSourceMeeting, "id", 3) + `
			ORDER BY created_at DESC, id DESC
			LIMIT $6
		`
	mrows, err := resultDB(ctx, r.DB).Query(ctx, meetingQuery, contactID, orgID, after.At, afterSource, after.ID, fetch)
	if err != nil {
		db.CaptureError(err, meetingQuery, nil, "ListTimeline meetings")
		return nil, errx.InternalError()
	}
	for mrows.Next() {
		var ev models.ContactTimelineEvent
		var id uuid.UUID
		var status, source, eventName, joinURL, canceledReason string
		var scheduledFor *time.Time
		if err := mrows.Scan(&id, &ev.At, &status, &source, &eventName, &scheduledFor, &joinURL, &canceledReason); err != nil {
			mrows.Close()
			db.CaptureError(err, "", nil, "ListTimeline meetings scan")
			return nil, errx.InternalError()
		}
		ev.Key = models.ContactTimelineKey{At: ev.At, Source: models.TimelineSourceMeeting, ID: id}
		switch status {
		case "rescheduled":
			ev.Type = models.TimelineMeetingRescheduled
		case "canceled":
			ev.Type = models.TimelineMeetingCanceled
		default:
			ev.Type = models.TimelineMeetingBooked
		}
		if eventName != "" {
			ev.Subject = &eventName
		}
		if source != "" {
			ev.Source = &source
		}
		if joinURL != "" {
			ev.JoinURL = &joinURL
		}
		if canceledReason != "" {
			ev.Reason = &canceledReason
		}
		ev.ScheduledFor = scheduledFor
		st := status
		ev.MeetingState = &st
		events = append(events, ev)
	}
	mrows.Close()
	if err := mrows.Err(); err != nil {
		db.CaptureError(err, meetingQuery, nil, "ListTimeline meetings rows")
		return nil, errx.InternalError()
	}

	// 7. Lifecycle: creation (with its first-touch source) and campaign /
	//    category membership changes, from contact_activities. Names were
	//    resolved when the row was written, so a renamed or deleted
	//    campaign still reads correctly.
	lifeQuery := `
			SELECT id, created_at, user_id, activity_type::text, metadata
			FROM contact_activities
			WHERE contact_id = $1
			  AND organization_id = $2
			  AND activity_type IN ('contact_created', 'campaign_added', 'campaign_removed', 'category_added', 'category_removed', 'form_submitted')
			  AND ` + timelineKeyset("created_at", models.TimelineSourceActivity, "id", 3) + `
			UNION ALL
			SELECT ev.id, ev.at, ev.actor_id, ev.kind, jsonb_build_object(
				'campaign_id', cam.id, 'campaign_name', cam.name, 'source', er.source,
				'actor', ev.actor, 'note', ev.note)
			FROM campaign_external_replies er
			JOIN campaigns cam ON cam.id = er.campaign_id AND cam.organization_id = er.organization_id
			CROSS JOIN LATERAL (VALUES
				(er.id, er.recorded_at, er.recorded_user_id, er.recorded_by, 'external_reply', er.note),
				(er.undo_id, er.undone_at, er.undone_user_id, er.undone_by, 'external_reply_undone', NULL)
			) ev(id, at, actor_id, actor, kind, note)
			WHERE er.contact_id = $1 AND er.organization_id = $2 AND ev.at IS NOT NULL
			  AND ` + timelineKeyset("ev.at", models.TimelineSourceActivity, "ev.id", 3) + `
			ORDER BY created_at DESC, id DESC
			LIMIT $6
		`
	lrows, err := resultDB(ctx, r.DB).Query(ctx, lifeQuery, contactID, orgID, after.At, afterSource, after.ID, fetch)
	if err != nil {
		db.CaptureError(err, lifeQuery, nil, "ListTimeline lifecycle")
		return nil, errx.InternalError()
	}
	for lrows.Next() {
		var ev models.ContactTimelineEvent
		var rowID uuid.UUID
		var typ string
		var meta map[string]any
		if err := lrows.Scan(&rowID, &ev.At, &ev.UserID, &typ, &meta); err != nil {
			lrows.Close()
			db.CaptureError(err, "", nil, "ListTimeline lifecycle scan")
			return nil, errx.InternalError()
		}
		ev.Type = models.ContactTimelineEventType(typ)
		ev.Key = models.ContactTimelineKey{At: ev.At, Source: models.TimelineSourceActivity, ID: rowID}
		str := func(k string) *string {
			if v, ok := meta[k].(string); ok && v != "" {
				return &v
			}
			return nil
		}
		id := func(k string) *uuid.UUID {
			if v, ok := meta[k].(string); ok {
				if u, perr := uuid.Parse(v); perr == nil {
					return &u
				}
			}
			return nil
		}
		switch ev.Type {
		case models.TimelineContactCreated:
			ev.Source = str("source")
			ev.SourceDetail = str("source_detail")
		case models.TimelineExternalReply, models.TimelineExternalReplyUndone:
			ev.Source = str("source")
			ev.SourceDetail = str("actor")
			ev.Content = str("note")
			ev.CampaignID = id("campaign_id")
			ev.CampaignName = str("campaign_name")
		case models.TimelineCampaignAdded, models.TimelineCampaignRemoved:
			ev.CampaignID = id("campaign_id")
			ev.CampaignName = str("campaign_name")
		case models.TimelineCategoryAdded, models.TimelineCategoryRemoved:
			ev.CategoryID = id("category_id")
			ev.CategoryTitle = str("category_title")
		case models.TimelineFormSubmitted:
			ev.FormID = id("form_id")
			ev.FormName = str("form_name")
		}
		events = append(events, ev)
	}
	lrows.Close()
	if err := lrows.Err(); err != nil {
		db.CaptureError(err, lifeQuery, nil, "ListTimeline lifecycle rows")
		return nil, errx.InternalError()
	}

	// 8. Website page views from any browser tied to the contact through
	//    an email-link ticket.
	hitQuery := `
			SELECT h.id, h.visitor_id, h.session_key, h.occurred_at,
			       h.url, h.path, h.title, h.referrer, h.referrer_domain, h.landing,
			       h.utm_source, h.utm_medium, h.utm_campaign, h.utm_term, h.utm_content,
			       h.device_type, h.os, h.browser, h.browser_version, h.device_brand,
			       h.language, h.timezone, h.screen_width, h.screen_height,
			       h.country_code, h.region, h.city
			FROM website_page_hits h
			WHERE h.organization_id = $1
			  AND h.visitor_id IN (SELECT id FROM website_visitors WHERE contact_id = $2)
			  AND ` + timelineKeyset("h.occurred_at", models.TimelineSourcePageHit, "h.id", 3) + `
			ORDER BY h.occurred_at DESC, h.id DESC
			LIMIT $6
		`
	hrows, err := resultDB(ctx, r.DB).Query(ctx, hitQuery, orgID, contactID, after.At, afterSource, after.ID, fetch)
	if err != nil {
		db.CaptureError(err, hitQuery, nil, "ListTimeline page hits")
		return nil, errx.InternalError()
	}
	for hrows.Next() {
		var h models.WebsitePageHit
		if err := hrows.Scan(
			&h.ID, &h.VisitorID, &h.SessionKey, &h.OccurredAt,
			&h.URL, &h.Path, &h.Title, &h.Referrer, &h.ReferrerDomain, &h.Landing,
			&h.UTMSource, &h.UTMMedium, &h.UTMCampaign, &h.UTMTerm, &h.UTMContent,
			&h.DeviceType, &h.OS, &h.Browser, &h.BrowserVersion, &h.DeviceBrand,
			&h.Language, &h.Timezone, &h.ScreenWidth, &h.ScreenHeight,
			&h.CountryCode, &h.Region, &h.City,
		); err != nil {
			hrows.Close()
			db.CaptureError(err, "", nil, "ListTimeline page hits scan")
			return nil, errx.InternalError()
		}
		hit := h
		ev := models.ContactTimelineEvent{
			Type:    models.TimelinePageHit,
			At:      h.OccurredAt,
			Key:     models.ContactTimelineKey{At: h.OccurredAt, Source: models.TimelineSourcePageHit, ID: h.ID},
			PageHit: &hit,
		}
		subject := h.Title
		if subject == "" {
			subject = h.Path
		}
		ev.Subject = &subject
		events = append(events, ev)
	}
	hrows.Close()
	if err := hrows.Err(); err != nil {
		db.CaptureError(err, hitQuery, nil, "ListTimeline page hits rows")
		return nil, errx.InternalError()
	}
	// Merge sort: newest first, ties broken exactly as each source query
	// broke them, so the page boundary is the same position everywhere.
	sort.Slice(events, func(i, j int) bool { return events[j].Key.Before(events[i].Key) })

	res := &models.ContactTimelineResult{Data: events}
	if len(events) > limit {
		res.Data = events[:limit]
		last := res.Data[limit-1].Key
		res.HasMore = true
		res.Pagination = models.Pagination{
			NextCursor: paging.EncodeMerged(last.At, int(last.Source), last.ID),
			HasMore:    true,
		}
	}
	return res, nil
}

// fillUTM reads the UTM parameters off a clicked link's destination, whether
// the send path stamped them or the author wrote them by hand.
func fillUTM(link *models.ContactLinkClick) {
	u, err := url.Parse(link.URL)
	if err != nil {
		return
	}
	q := u.Query()
	link.UTMSource = q.Get("utm_source")
	link.UTMMedium = q.Get("utm_medium")
	link.UTMCampaign = q.Get("utm_campaign")
	link.UTMTerm = q.Get("utm_term")
	link.UTMContent = q.Get("utm_content")
}

// verificationFromRequest normalises a verdict a caller supplied with a
// contact. Empty means none; an unrecognised value is the caller's error.
func verificationFromRequest(status, provider string) (*models.ContactVerificationWrite, *errx.Error) {
	status = strings.TrimSpace(status)
	if status == "" {
		return nil, nil
	}
	provider = strings.TrimSpace(provider)
	if provider != "" {
		if _, ok := emailverify.KnownVocabulary(provider); !ok {
			return nil, errx.NewWithIdentifier(errx.BadRequest, "unknown_verification_provider",
				"unknown verification_provider "+strconv.Quote(provider))
		}
	}
	v, ok := emailverify.NormalizeExternal(provider, status)
	if !ok {
		return nil, errx.NewWithIdentifier(errx.BadRequest, "unknown_verification_status",
			"verification_status "+strconv.Quote(status)+" is not a value any known verification service writes")
	}
	name := provider
	if name == "" {
		name = "imported"
	} else if k, ok := emailverify.KnownVocabulary(provider); ok {
		name = k
	}
	return &models.ContactVerificationWrite{
		Status:    string(v.Status),
		SubStatus: string(v.SubStatus),
		Reason:    "imported verdict: " + strings.ToLower(status),
		Provider:  name,
		Source:    models.VerificationSourceImported,
	}, nil
}
