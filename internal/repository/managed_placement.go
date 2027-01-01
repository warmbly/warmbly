package repository

import (
	"context"
	"crypto/sha256"
	"errors"
	"sort"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/mailhost"
)

var ErrManagedPanelUnavailable = errors.New("managed placement panel unavailable")

// Only active diagnostic participants in the paid Regular pool share this panel.
var managedParticipantSQL = poolEligibleSQL + `
 AND ea.test_mode='diagnostic' AND ea.warmup IS NOT NULL AND ea.warmup_paused_at IS NULL
 AND ea.warmup_stopped_at IS NULL AND ea.warmup_pool_type='premium' AND ea.warmup_top_admitted_at IS NULL
 AND wpp.health_state='healthy' AND wp.pool_type='premium'
 AND ea.worker_id IS NOT NULL AND ea.provider IN ('gmail','outlook')
 AND NOT EXISTS(SELECT 1 FROM pool_link_mailboxes link WHERE link.email_account_id=ea.id)
 AND ea.last_synced_at >= NOW()-INTERVAL '2 hours'
 AND EXISTS(SELECT 1 FROM fleet_nodes node WHERE node.id=ea.worker_id AND node.active
     AND node.warmup_send_protocol>=2 AND node.last_seen_at>NOW()-INTERVAL '10 minutes')
 AND EXISTS(SELECT 1 FROM subscriptions sub WHERE sub.organization_id=ea.organization_id
   AND ((sub.managed_at IS NOT NULL AND (sub.managed_until IS NULL OR sub.managed_until>NOW()))
        OR (sub.stripe_subscription_id IS NOT NULL AND sub.status IN ('active','trialing'))))
 AND ` + partnerLaneSQL("ea", "'placement'")

var managedSenderSQL = `ea.organization_id=$1 AND ea.id=$2 AND ea.test_send_enabled AND ea.auth_state='passing'
 AND EXISTS (SELECT 1 FROM warmup_pool_participants wpp JOIN warmup_pools wp ON wp.id=wpp.pool_id
   WHERE wpp.email_account_id=ea.id AND wpp.participant_role='sender_receiver' AND ` + managedParticipantSQL + `)`

// $4 exempts the test being rechecked from its own seven-day reservation.
var managedRecipientSQL = `WITH sender AS (
 SELECT ea.id,ea.email,ea.user_id,ea.organization_id,COALESCE(NULLIF(btrim(ea.send_as_email),''),ea.email) AS address
 FROM email_accounts ea WHERE ` + managedSenderSQL + `
 )
 SELECT ` + seedSelectCols + `,sender.address,sender.email
 FROM sender CROSS JOIN email_accounts ea
 JOIN warmup_pool_participants wpp ON wpp.email_account_id=ea.id JOIN warmup_pools wp ON wp.id=wpp.pool_id
 WHERE ea.id=ANY($3::uuid[]) AND ea.organization_id<>sender.organization_id AND ea.user_id<>sender.user_id
   AND ea.test_receive_enabled AND ` + managedParticipantSQL + `
   AND lower(split_part(ea.email,'@',2)) NOT IN (lower(split_part(sender.address,'@',2)),lower(split_part(sender.email,'@',2)))
   AND NOT recipient_suppressed(sender.organization_id,lower(ea.email))
   AND NOT recipient_suppressed(ea.organization_id,lower(sender.address))
   AND NOT recipient_suppressed(ea.organization_id,lower(sender.email))
   AND NOT EXISTS (
     SELECT 1 FROM managed_placement_assignments m JOIN placement_results pr ON pr.id=m.result_id
     WHERE m.recipient_account_id=ea.id AND pr.test_id IS DISTINCT FROM $4::uuid
       AND (m.started_at>NOW()-INTERVAL '7 days' OR pr.folder='pending'))
   AND NOT EXISTS (
     SELECT 1 FROM managed_placement_assignments m JOIN placement_results pr ON pr.id=m.result_id
     WHERE m.sender_account_id=ea.id AND m.recipient_account_id=sender.id AND pr.folder='pending')
   AND NOT EXISTS (
     SELECT 1 FROM warmup_tokens pending JOIN tasks t ON t.id=pending.task_id
     WHERE ((pending.sender_account_id=sender.id AND pending.recipient_account_id=ea.id)
         OR (pending.sender_account_id=ea.id AND pending.recipient_account_id=sender.id))
       AND t.status IN ('pending','active','completed') AND t.send_released_at IS NULL
       AND t.send_executor_started_at IS NULL AND t.send_result_applied_at IS NULL AND pending.expires_at>NOW())
   AND ` + firstConversationSQL("sender.id", "ea.id", "NULL::uuid", "'infinity'::timestamptz")

func (r *placementRepository) ManagedRecipients(ctx context.Context, org, sender uuid.UUID, candidates []uuid.UUID) ([]SeedAccount, error) {
	return managedRecipients(ctx, r.db, org, sender, candidates, nil)
}

func managedRecipients(ctx context.Context, db sendResultDB, org, sender uuid.UUID, candidates []uuid.UUID, test *uuid.UUID) ([]SeedAccount, error) {
	if !config.ManagedPlacementEnabled() || len(candidates) == 0 {
		return nil, nil
	}
	rules, err := warmupRoutingRules(ctx, db, org)
	if err != nil {
		return nil, err
	}
	rows, err := db.Query(ctx, managedRecipientSQL, org, sender, candidates, test)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []SeedAccount
	for rows.Next() {
		var s SeedAccount
		var from, original string
		if err := rows.Scan(&s.ID, &s.OrganizationID, &s.UserID, &s.Email, &s.Name, &s.Provider, &s.MailHost, &s.Status, &s.WorkerID, &s.SeedScope, &from, &original); err != nil {
			return nil, err
		}
		if !managedRouteAllowed(rules, original, s.Email) || !managedRouteAllowed(rules, from, s.Email) {
			continue
		}
		host := mailhost.ForMailbox(s.MailHost, s.Provider, s.Email)
		if (host == mailhost.GoogleWorkspace && s.Provider == "gmail") || (host == mailhost.Microsoft365 && s.Provider == "outlook") {
			s.MailHost = string(host)
			out = append(out, s)
		}
	}
	return out, rows.Err()
}

func managedRouteAllowed(rules []models.WarmupRoutingRule, from, to string) bool {
	for i := range rules {
		if rules[i].Matches(from, to) {
			return rules[i].Weight > 0
		}
	}
	return true
}

func reserveManagedPanel(ctx context.Context, tx pgx.Tx, b PlacementBundle) error {
	t := b.Test
	if t.OrganizationID == nil || t.SenderAccountID == nil || len(b.Managed) == 0 || len(b.Results) != len(b.Managed) || len(b.Tasks) != len(b.Managed) {
		return ErrManagedPanelUnavailable
	}
	orgs := []string{t.OrganizationID.String()}
	ids := make([]uuid.UUID, 0, len(b.Managed))
	for _, seed := range b.Managed {
		if seed.OrganizationID == nil || seed.AccountID == nil {
			return ErrManagedPanelUnavailable
		}
		orgs = append(orgs, seed.OrganizationID.String())
		ids = append(ids, *seed.AccountID)
	}
	// Serialize the weekly allowances in one order, even when two senders pick each other.
	sort.Strings(orgs)
	for i, org := range orgs {
		if i > 0 && orgs[i-1] == org {
			return ErrManagedPanelUnavailable
		}
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1,275))`, org); err != nil {
			return err
		}
	}
	room, err := managedCapacity(ctx, tx, *t.OrganizationID, *t.SenderAccountID)
	if err != nil {
		return err
	}
	if room < len(ids) {
		return ErrManagedPanelUnavailable
	}
	rows, err := managedRecipients(ctx, tx, *t.OrganizationID, *t.SenderAccountID, ids, nil)
	if err != nil {
		return err
	}
	if len(rows) != len(ids) {
		return ErrManagedPanelUnavailable
	}
	available := make(map[uuid.UUID]SeedAccount, len(rows))
	for _, r := range rows {
		available[r.ID] = r
	}
	counts := map[string]int{}
	domains := map[string]bool{}
	for i, seed := range b.Managed {
		r, ok := available[*seed.AccountID]
		domain := strings.ToLower(models.EmailDomain(r.Email))
		if !ok || r.OrganizationID == nil || *r.OrganizationID != *seed.OrganizationID || r.Email != seed.Address || domain == "" || domains[domain] || r.MailHost != b.Results[i].Family {
			return ErrManagedPanelUnavailable
		}
		domains[domain] = true
		counts[r.MailHost]++
	}
	if !models.ValidManagedSample(counts, len(ids)) {
		return ErrManagedPanelUnavailable
	}
	return nil
}

func storeManagedPanel(ctx context.Context, tx pgx.Tx, b PlacementBundle) error {
	batch := &pgx.Batch{}
	for i, seed := range b.Managed {
		digest := sha256.Sum256([]byte(strings.ToLower(seed.Address)))
		batch.Queue(`INSERT INTO managed_placement_assignments(result_id,sender_account_id,recipient_account_id,recipient_organization_id,recipient_digest)
 VALUES($1,$2,$3,$4,$5)`, b.Results[i].ID, b.Test.SenderAccountID, seed.AccountID, seed.OrganizationID, digest[:])
	}
	return tx.SendBatch(ctx, batch).Close()
}

// The address is resolved only on the dispatch path. A changed identity invalidates the slot.
func (r *placementRepository) ManagedDestination(ctx context.Context, org, task uuid.UUID) (string, error) {
	var address string
	err := r.db.QueryRow(ctx, `SELECT ea.email FROM placement_results pr JOIN placement_tests pt ON pt.id=pr.test_id
 JOIN managed_placement_assignments m ON m.result_id=pr.id
 JOIN email_accounts ea ON ea.id=m.recipient_account_id AND ea.organization_id=m.recipient_organization_id
 WHERE pt.organization_id=$1 AND pr.task_id=$2 AND pt.panel='managed' AND pt.status='running'
 AND pr.folder='pending' AND m.sender_account_id=pt.sender_account_id AND m.started_at IS NULL
 AND sha256(convert_to(lower(ea.email),'UTF8'))=m.recipient_digest`, org, task).Scan(&address)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", ErrManagedPanelUnavailable
	}
	return address, err
}

// Recheck the envelope and both participants immediately before each irreversible start.
func checkManagedPlacement(ctx context.Context, tx pgx.Tx, task, mailbox, org uuid.UUID, recipients []string, begin bool) error {
	var test, result uuid.UUID
	var recipient, receiverOrg *uuid.UUID
	var panel, provider string
	var ready bool
	err := tx.QueryRow(ctx, `SELECT pt.panel,pt.id,pr.id,pr.provider,m.recipient_account_id,m.recipient_organization_id,
   COALESCE(pt.status='running' AND pr.folder='pending' AND m.sender_account_id=sender.id
     AND NOT EXISTS (SELECT 1 FROM placement_results other WHERE other.test_id=pt.id AND other.folder IN ('failed','cancelled'))
     AND lower(pt.sender_email)=lower(COALESCE(NULLIF(btrim(sender.send_as_email),''),sender.email))
     AND m.started_at IS NULL AND m.recipient_digest=sha256(convert_to(lower(ea.email),'UTF8')),false)
 FROM placement_results pr JOIN placement_tests pt ON pt.id=pr.test_id
 JOIN email_accounts sender ON sender.id=pt.sender_account_id
 LEFT JOIN managed_placement_assignments m ON m.result_id=pr.id
 LEFT JOIN email_accounts ea ON ea.id=m.recipient_account_id
 WHERE pr.task_id=$1 AND sender.id=$2 AND pt.organization_id=$3 FOR SHARE OF pt`, task, mailbox, org).
		Scan(&panel, &test, &result, &provider, &recipient, &receiverOrg, &ready)
	if errors.Is(err, pgx.ErrNoRows) {
		return ErrSendAdmissionDenied
	}
	if err != nil {
		return err
	}
	if panel != models.PlacementPanelManaged {
		return nil
	}
	if !ready || !config.ManagedPlacementEnabled() || recipient == nil || receiverOrg == nil || len(recipients) != 1 {
		return ErrSendAdmissionDenied
	}
	if err = lockConversation(ctx, tx, mailbox, *recipient); err != nil {
		return err
	}
	if _, err = tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1,273))`, recipient.String()); err != nil {
		return err
	}
	rows, err := managedRecipients(ctx, tx, org, mailbox, []uuid.UUID{*recipient}, &test)
	if err != nil {
		return err
	}
	if len(rows) != 1 || rows[0].OrganizationID == nil || *rows[0].OrganizationID != *receiverOrg || rows[0].MailHost != provider || !strings.EqualFold(rows[0].Email, recipients[0]) {
		return ErrSendAdmissionDenied
	}
	bounced, err := scanBounced(ctx, tx, warmupBouncedOneSQL, *recipient)
	if err != nil {
		return err
	}
	c := models.WarmupPartnerCandidate{BouncedBy: bounced[*recipient]}
	if c.BouncedFrom(&org) || models.WarmupRecipientBouncedOut(len(c.BouncedBy)) {
		return ErrSendAdmissionDenied
	}
	var week partnerWeek
	if err = tx.QueryRow(ctx, `SELECT `+warmupInboundColumns+warmupInboundSQL+` AND wt.recipient_account_id=$1`, *recipient).Scan(&week.delivered, &week.arrived, &week.lostBy); err != nil {
		return err
	}
	var room bool
	if err = tx.QueryRow(ctx, warmupInboxRoomSQL, *recipient, inboundSharePercent(string(models.WarmupPoolPremium))).Scan(&room); err != nil {
		return err
	}
	if !room || week.unreachable() {
		return ErrSendAdmissionDenied
	}
	// The panel already holds today's UTC slots. Exclude this task to recheck its own slot once.
	var budget bool
	if err = tx.QueryRow(ctx, `SELECT ea.campaign_limit >
 (SELECT COUNT(*) FROM tasks t WHERE t.email_account_id=ea.id AND `+campaignSendToday+`) +
 (`+placementSentTodaySQL+` AND t.email_account_id=ea.id AND t.id<>$2)
 FROM email_accounts ea WHERE ea.id=$1 AND ea.organization_id=$3`, mailbox, task, org).Scan(&budget); err != nil {
		return err
	}
	if !budget {
		return ErrSendAdmissionDenied
	}
	if begin {
		// Once the worker has checked the envelope, only the private assignment needs to persist.
		tag, err := tx.Exec(ctx, `WITH started AS (
 UPDATE managed_placement_assignments SET started_at=clock_timestamp()
 WHERE result_id=$1 AND started_at IS NULL RETURNING result_id)
 UPDATE tasks SET send_recipients=NULL WHERE id=$2 AND EXISTS (SELECT 1 FROM started)`, result, task)
		if err != nil {
			return err
		}
		if tag.RowsAffected() != 1 {
			return ErrSendAdmissionDenied
		}
	}
	return nil
}

// Reservation checks the same live counters as the sender preview.
func (r *placementRepository) ManagedCapacity(ctx context.Context, org, sender uuid.UUID) (int, error) {
	return managedCapacity(ctx, r.db, org, sender)
}

func managedCapacity(ctx context.Context, db sendResultDB, org, sender uuid.UUID) (int, error) {
	var zone string
	var shared, rolling, diagnostic, campaign int
	err := db.QueryRow(ctx, `
 SELECT COALESCE(NULLIF(ea.timezone,''),NULLIF(o.timezone,''),'UTC'),
   COALESCE(ea.shared_daily_limit,ea.campaign_limit+ea.warmup_max),
   COALESCE(ea.rolling_recipient_limit,ea.campaign_limit+ea.warmup_max),ea.warmup_max,
   ea.campaign_limit - (SELECT COUNT(*) FROM tasks t WHERE t.email_account_id=ea.id AND `+campaignSendToday+`) -
   (`+placementSentTodaySQL+` AND t.email_account_id=ea.id)
 FROM email_accounts ea JOIN organizations o ON o.id=ea.organization_id
 WHERE `+managedSenderSQL+` AND NOT ea.send_recovery_hold
   AND (ea.send_cooldown_until IS NULL OR ea.send_cooldown_until<=NOW())
   AND NOT EXISTS (SELECT 1 FROM placement_tests pt WHERE pt.organization_id=$1 AND pt.panel='managed'
     AND (pt.status='running' OR (pt.created_at>NOW()-INTERVAL '7 days' AND EXISTS (
       SELECT 1 FROM placement_results pr LEFT JOIN managed_placement_assignments m ON m.result_id=pr.id
       WHERE pr.test_id=pt.id AND (pr.sent_at IS NOT NULL OR m.started_at IS NOT NULL)))))
   AND NOT EXISTS (SELECT 1 FROM placement_tests pt JOIN placement_results pr ON pr.test_id=pt.id
     WHERE pt.sender_account_id=ea.id AND pt.status='running' AND pr.folder='pending' AND pr.sent_at IS NULL)
`, org, sender).Scan(&zone, &shared, &rolling, &diagnostic, &campaign)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}
	used, err := countOutboundUsage(ctx, db, sender, uuid.Nil, zone)
	if err != nil {
		return 0, err
	}
	return max(0, min(campaign, shared-used.today, rolling-used.rolling, diagnostic-used.diagnostic)), nil
}
