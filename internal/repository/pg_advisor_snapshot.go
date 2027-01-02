package repository

import (
	"context"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
)

// AdvisorSection names a snapshot section that loads on its own.
type AdvisorSection string

const (
	AdvisorSectionCampaigns AdvisorSection = "campaigns"
	AdvisorSectionSteps     AdvisorSection = "steps"
	AdvisorSectionLists     AdvisorSection = "lists"
	AdvisorSectionOrg       AdvisorSection = "org"
)

// SectionFailed reports whether sec did not load this run.
func (s *AdvisorSnapshot) SectionFailed(sec AdvisorSection) bool {
	_, failed := s.Failed[sec]
	return failed
}

func (s *AdvisorSnapshot) fail(sec AdvisorSection, err error) {
	if err == nil {
		return
	}
	if s.Failed == nil {
		s.Failed = map[AdvisorSection]error{}
	}
	s.Failed[sec] = err
}

// LoadSnapshot reads one org's advisor view. Every section is best-effort: a
// single failing rollup must not cost the org its whole evaluation, because a
// partial snapshot still produces correct findings for the parts that loaded.
// A section that fails is recorded in Failed, so the detectors that read it
// are held for the run rather than run on empty data.
func (r *advisorRepository) LoadSnapshot(ctx context.Context, orgID uuid.UUID, now time.Time) (*AdvisorSnapshot, error) {
	snap := &AdvisorSnapshot{
		OrganizationID: orgID,
		Now:            now,
		Lists:          map[uuid.UUID]AdvisorListStats{},
	}

	mailboxes, err := r.SenderHealth(ctx, orgID, now)
	if err != nil {
		// Mailboxes are the one section worth failing on: almost every detector
		// is scoped to a mailbox, and an empty list would look like "org has no
		// mailboxes" and resolve every open finding.
		return nil, err
	}
	snap.Mailboxes = mailboxes

	snap.Campaigns, err = r.loadCampaigns(ctx, orgID)
	snap.fail(AdvisorSectionCampaigns, err)
	snap.Steps, err = r.loadSteps(ctx, orgID)
	snap.fail(AdvisorSectionSteps, err)
	snap.Lists, err = r.loadListStats(ctx, orgID)
	snap.fail(AdvisorSectionLists, err)
	snap.Org, err = r.loadOrgStats(ctx, orgID)
	snap.fail(AdvisorSectionOrg, err)

	return snap, nil
}

func (r *advisorRepository) SenderHealth(ctx context.Context, orgID uuid.UUID, now time.Time) ([]AdvisorMailbox, error) {
	// Bounce/complaint attribution runs through tasks: deliverability_events
	// carries task_id, not email_account_id, so a mailbox's complaints are the
	// events whose task was sent by it.
	query := `
		SELECT
			ea.id, ea.email, ea.name, ea.status::text, ea.provider::text,
			-- email_accounts.created_at is a naive UTC timestamp, so it has to be
			-- anchored before subtracting from NOW() (timestamptz).
			GREATEST(0, (EXTRACT(EPOCH FROM (NOW() - (ea.created_at AT TIME ZONE 'UTC'))) / 86400)::int) AS age_days,
			ea.campaign_limit, ea.min_wait_time,
			ea.tracking_domain, ea.tracking_domain_verified,
			ea.auth_state, ea.auth_spf, ea.auth_dkim, ea.auth_dmarc, ea.auth_dmarc_policy, ea.auth_reason, ea.auth_failing_since,
			(ea.warmup IS NOT NULL AND ea.warmup_paused_at IS NULL) AS warmup_active,
			-- Stop also stamps warmup_paused_at; a stopped mailbox is off, not paused.
			(ea.warmup IS NOT NULL AND ea.warmup_paused_at IS NOT NULL AND ea.warmup_stopped_at IS NULL) AS warmup_paused,
			ea.warmup_base, ea.warmup_max, ea.warmup_increase, ea.warmup_reply_rate,
			-- Cloud reports the pool it warms a mailbox in; the local column is only the local pool's.
			COALESCE(enr.health_pool_type, ea.warmup_pool_type, 'free'),
			-- Any enrollment row hands warmup to Cloud, as the local scheduler's stand-down reads it.
			enr.email_account_id IS NOT NULL AS cloud_owns_warmup,
			ea.external_warmup,
			ea.risk_band::text,
			COALESCE(sent.d7, 0), COALESCE(sent.d1, 0), COALESCE(sent.d30, 0),
			COALESCE(dl.bounces, 0), COALESCE(dl.complaints, 0),
			COALESCE(w.sent7, 0), COALESCE(w.recv7, 0),
			ws.major, ws.major_spam, ws.other, ws.other_spam,
			CASE WHEN cstatus.cloud_only THEN 'blocked' ELSE COALESCE(p.health_state, '') END, COALESCE(p.last_health_score, 0),
			CASE WHEN cstatus.cloud_only THEN '` + models.WarmupReasonCloudEvidenceUnavailable + `' ELSE COALESCE(p.last_health_reason, '') END,
			(NOT cstatus.cloud_only AND COALESCE(p.blocked_until > NOW(), false)) AS pool_blocked,
			COALESCE(err.n, 0),
			COALESCE(camp.active, false), COALESCE(camp.tracked, false),
			ea.send_lifecycle, ea.send_lifecycle_since, ea.advisor_cold_cap, ea.advisor_cold_since,
			COALESCE(fresh.major, 0), COALESCE(fresh.major_spam, 0),
			inb.delivered, inb.arrived, inb.lost_by, bnc.orgs,
			ea.auth_method, COALESCE(via.api, 0), COALESCE(via.smtp, 0),
			EXISTS (SELECT 1 FROM email_accounts_oauth gs WHERE gs.email_account_id = ea.id AND '` + models.GoogleFullMailScope + `' = ANY(gs.granted_scopes)),
			COALESCE(wsd.recipient_group, ''), COALESCE(wsd.delivered, 0), COALESCE(wsd.spam, 0), COALESCE(wsd.expected_spam, 0)
		FROM email_accounts ea
		LEFT JOIN warmup_strict_domains wsd ON wsd.ended_at IS NULL AND wsd.domain = lower(split_part(ea.email, '@', 2))
		LEFT JOIN LATERAL (
			-- Google writes its own Message-ID on an API send and keeps ours on an SMTP one.
			SELECT COUNT(*) FILTER (WHERE wt.sent_message_id ILIKE '%@mail.gmail.com>') AS api,
			       COUNT(*) FILTER (WHERE wt.sent_message_id NOT ILIKE '%@mail.gmail.com>') AS smtp
			FROM warmup_tokens wt
			WHERE wt.sender_account_id = ea.id AND wt.created_at > NOW() - INTERVAL '7 days' AND wt.sent_message_id <> ''
		) via ON ea.provider = 'gmail'
		LEFT JOIN cloud_link_mailboxes enr ON enr.email_account_id = ea.id
		LEFT JOIN LATERAL (
			SELECT
				COUNT(*) FILTER (WHERE t.completed_at > NOW() - INTERVAL '7 days')  AS d7,
				COUNT(*) FILTER (WHERE t.completed_at > NOW() - INTERVAL '1 day')   AS d1,
				COUNT(*) FILTER (WHERE t.completed_at > NOW() - INTERVAL '30 days') AS d30
			FROM tasks t
			WHERE t.email_account_id = ea.id
			  AND t.task_type = 'campaign' AND ` + completedSendTaskSQL("t") + `
			  AND t.completed_at > NOW() - INTERVAL '30 days'
			  AND ` + taskDispatchedEmail + `
		) sent ON true
		-- One pass per org: no index bounds a single mailbox's events, so a lateral rescanned the window per mailbox.
		LEFT JOIN (
			SELECT
				t2.email_account_id,
				-- Hard bounces only, on the pool health model's terms: a full mailbox, a block or a transient failure is not about the address.
				COUNT(*) FILTER (WHERE de.event_type = 'bounce'
					AND COALESCE(de.metadata->>'bounce_cause', '') NOT IN ('mailbox_full', 'reputation_block', 'transient')) AS bounces,
				COUNT(*) FILTER (WHERE de.event_type = 'complaint') AS complaints
			FROM deliverability_events de
			JOIN tasks t2 ON t2.id = de.task_id
			WHERE t2.email_account_id IN (SELECT id FROM email_accounts WHERE organization_id = $1)
			  AND de.event_type IN ('bounce', 'complaint')
			  AND de.created_at > NOW() - INTERVAL '30 days'
			GROUP BY t2.email_account_id
		) dl ON dl.email_account_id = ea.id
		LEFT JOIN LATERAL (
			SELECT
				COALESCE(SUM(emails_sent), 0)    AS sent7,
				COALESCE(SUM(emails_replied), 0) AS recv7
			FROM warmup_statistics wst
			WHERE wst.email_account_id = ea.id AND wst.date > CURRENT_DATE - 7
		) w ON true
		LEFT JOIN LATERAL (` + placementEvidenceSQL("ea.id", "$2") + `
		) ws ON true
		LEFT JOIN LATERAL (
			SELECT f.major, f.major_spam FROM (` + placementEvidenceSQL("ea.id", "GREATEST($2, ea.advisor_cold_since)") + `) f
			WHERE ea.advisor_cold_cap IS NOT NULL
		) fresh ON true
		LEFT JOIN LATERAL (` + warmupKnownStandingSQL("ea.id") + `
		) p ON true
		-- Unknown Cloud evidence reads as unavailable unless a real hold stands beside it.
		CROSS JOIN LATERAL (SELECT (` + cloudStandingUnknownSQL("ea.id") + ` AND NOT ` + liveHoldSQL("p") + `) AS cloud_only) cstatus
		LEFT JOIN LATERAL (
			SELECT COUNT(*) AS n
			FROM email_account_errors eae
			WHERE eae.email_account_id = ea.id
			  AND eae.resolved_at IS NULL
			  AND eae.created_at > NOW() - INTERVAL '7 days'
			  AND NOT ` + mailTransientBlipSQL("eae") + `
		) err ON true
		LEFT JOIN LATERAL (
			SELECT ` + warmupInboundColumns + ` ` + warmupInboundSQL + `
			  AND wt.recipient_account_id = ea.id
		) inb ON true
		LEFT JOIN LATERAL (
			SELECT COUNT(DISTINCT s.organization_id) AS orgs` + warmupBouncedFromSQL("wt.recipient_account_id = ea.id") + `
		) bnc ON true
		LEFT JOIN LATERAL (
			-- A mailbox counts as "in an active campaign" on ResolveCampaignSenderPool's terms:
			-- an enabled sender, a tag match, or the all-active fallback, and never a seed mailbox.
			-- tracked: one of them puts a pixel or wrapped links on the mailbox's host (UTM tags alone do not).
			SELECT true AS active,
			       bool_or((c.open_tracking OR c.link_tracking)
			               AND NOT (c.tracking_domain <> '' AND c.tracking_domain_verified)) AS tracked
			FROM campaigns c
			WHERE c.organization_id = ea.organization_id
			  AND c.status = 'active'
			  AND ea.seed_scope IS NULL
			  AND (
			    EXISTS (SELECT 1 FROM campaign_senders cs WHERE cs.campaign_id = c.id AND cs.email_account_id = ea.id AND cs.enabled)
			    OR EXISTS (
			      SELECT 1 FROM campaign_email_tags cet
			      JOIN email_tags et ON et.tag_id = cet.tag_id
			      WHERE cet.campaign_id = c.id AND et.email_id = ea.id
			    )
			    OR (
			      ea.status = 'active'
			      AND c.sender_strategy <> 'explicit'
			      AND NOT EXISTS (SELECT 1 FROM campaign_email_tags cet WHERE cet.campaign_id = c.id)
			      AND NOT EXISTS (
			        SELECT 1 FROM campaign_senders cs
			        JOIN email_accounts sea ON sea.id = cs.email_account_id
			        WHERE cs.campaign_id = c.id AND cs.enabled
			          AND sea.organization_id = c.organization_id AND sea.status = 'active' AND sea.seed_scope IS NULL
			      )
			    )
			  )
			HAVING COUNT(*) > 0
		) camp ON true
		WHERE ea.organization_id = $1
		ORDER BY ea.created_at ASC`

	rows, err := r.db.Query(ctx, query, orgID, models.WarmupPlacementWindowStart(now))
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := []AdvisorMailbox{}
	for rows.Next() {
		var m AdvisorMailbox
		if err := rows.Scan(
			&m.ID, &m.Email, &m.Name, &m.Status, &m.Provider, &m.AgeDays,
			&m.CampaignLimit, &m.MinWaitTime,
			&m.TrackingDomain, &m.TrackingDomainVerified,
			&m.AuthState, &m.AuthSPF, &m.AuthDKIM, &m.AuthDMARC, &m.AuthDMARCPolicy, &m.AuthReason, &m.AuthFailingSince,
			&m.WarmupActive, &m.WarmupPaused,
			&m.WarmupBase, &m.WarmupMax, &m.WarmupIncrease, &m.WarmupReplyRate, &m.WarmupPoolType,
			&m.CloudOwnsWarmup, &m.ExternalWarmup,
			&m.RiskBand,
			&m.ColdSent7d, &m.ColdSent1d, &m.ColdSent30d,
			&m.Bounces30d, &m.Complaints30d,
			&m.WarmupSent7d, &m.WarmupRecv7d,
			&m.WarmupPlacement.MajorDelivered, &m.WarmupPlacement.MajorSpam,
			&m.WarmupPlacement.OtherDelivered, &m.WarmupPlacement.OtherSpam,
			&m.PoolHealth, &m.PoolHealthScore, &m.PoolHealthReason, &m.PoolBlocked,
			&m.UnresolvedErrs, &m.InActiveCampaign, &m.TrackedOnMailboxHost,
			&m.SendLifecycle, &m.LifecycleSince, &m.AdvisorCap, &m.AdvisorSince,
			&m.AdvisorPlacement.MajorDelivered, &m.AdvisorPlacement.MajorSpam,
			&m.WarmupDelivered7d, &m.WarmupArrived7d, &m.WarmupLostBy7d, &m.WarmupBouncedBy7d,
			&m.AuthMethod, &m.WarmupViaAPI7d, &m.WarmupViaSMTP7d, &m.GoogleFullAccess,
			&m.StrictDomainGroup, &m.StrictDomainDelivered, &m.StrictDomainSpam, &m.StrictDomainExpectedSpam,
		); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

func (r *advisorRepository) loadCampaigns(ctx context.Context, orgID uuid.UUID) ([]AdvisorCampaign, error) {
	// Campaign funnel comes from campaign_contact_progress, which already
	// records per (campaign, contact, step) sent/open/click/reply/bounce. That
	// keeps this one join instead of re-deriving the funnel from events.
	query := `
		SELECT
			c.id, c.name, c.status::text,
			c.daily_limit, c.open_tracking, c.link_tracking, c.unsubscribe_header,
			c.stop_on_reply, c.text_only,
			COALESCE(NULLIF(c.timezone, ''), (SELECT NULLIF(o.timezone, '') FROM organizations o WHERE o.id = c.organization_id), 'UTC'), c.days, to_char(c.start_time, 'HH24:MI'), to_char(c.end_time, 'HH24:MI'),
			COALESCE(c.schedule_windows, '{}'::jsonb),
			c.sender_strategy, c.rotation_mode, c.esp_match_mode,
			c.ramp_enabled, c.ramp_start, c.ramp_ceiling,
			c.tracking_domain, c.tracking_domain_verified,
			c.created_at, c.last_status_change_at,
			COALESCE(snd.n, 0), COALESCE(snd.capacity, 0),
			(SELECT COUNT(*) FROM campaign_senders cs WHERE cs.campaign_id = c.id AND cs.enabled),
			(SELECT COUNT(*) FROM campaign_email_tags cet WHERE cet.campaign_id = c.id),
			COALESCE(st.total, 0), COALESCE(st.emails, 0), COALESCE(ab.n, 0),
			COALESCE(f.sent, 0), COALESCE(f.opened, 0), COALESCE(f.clicked, 0),
			COALESCE(f.replied, 0), COALESCE(f.bounced, 0),
			COALESCE(cx.complaints, 0),
			COALESCE(l.total, 0), COALESCE(l.remaining, 0)
		FROM campaigns c
		LEFT JOIN LATERAL (
			SELECT COUNT(DISTINCT ea.id) AS n, COALESCE(SUM(ea.campaign_limit), 0) AS capacity
			FROM email_accounts ea
			WHERE ea.organization_id = c.organization_id
			  AND ea.status = 'active'
			  AND ea.seed_scope IS NULL
			  AND (
			    EXISTS (SELECT 1 FROM campaign_senders cs WHERE cs.campaign_id = c.id AND cs.email_account_id = ea.id AND cs.enabled)
			    OR EXISTS (
			      SELECT 1 FROM campaign_email_tags cet
			      JOIN email_tags et ON et.tag_id = cet.tag_id
			      WHERE cet.campaign_id = c.id AND et.email_id = ea.id
			    )
			    -- The "all active mailboxes" fallback, on ResolveCampaignSenderPool's terms.
			    OR (
			      c.sender_strategy <> 'explicit'
			      AND NOT EXISTS (SELECT 1 FROM campaign_email_tags cet WHERE cet.campaign_id = c.id)
			      AND NOT EXISTS (
			        SELECT 1 FROM campaign_senders cs
			        JOIN email_accounts sea ON sea.id = cs.email_account_id
			        WHERE cs.campaign_id = c.id AND cs.enabled
			          AND sea.organization_id = c.organization_id AND sea.status = 'active' AND sea.seed_scope IS NULL
			      )
			    )
			  )
		) snd ON true
		LEFT JOIN LATERAL (
			SELECT COUNT(*) AS total,
			       COUNT(*) FILTER (WHERE COALESCE(s.kind, 'email') = 'email') AS emails
			FROM sequences s WHERE s.campaign_id = c.id
		) st ON true
		LEFT JOIN LATERAL (
			SELECT COUNT(*) AS n FROM campaign_ab_variants v
			WHERE v.campaign_id = c.id AND v.is_active
		) ab ON true
		LEFT JOIN LATERAL (
			SELECT
				COUNT(*) FILTER (WHERE ccp.sent_at IS NOT NULL)    AS sent,
				COUNT(*) FILTER (WHERE ccp.opened_at IS NOT NULL)  AS opened,
				COUNT(*) FILTER (WHERE ccp.clicked_at IS NOT NULL) AS clicked,
				COUNT(*) FILTER (WHERE ccp.replied_at IS NOT NULL) AS replied,
				COUNT(*) FILTER (WHERE ccp.bounced_at IS NOT NULL) AS bounced
			FROM campaign_contact_progress ccp
			WHERE ccp.campaign_id = c.id
			  AND ccp.sent_at > NOW() - INTERVAL '30 days'
			  AND ` + progressIsEmailStep("ccp") + `
		) f ON true
		LEFT JOIN LATERAL (
			SELECT COUNT(*) AS complaints FROM deliverability_events de
			WHERE de.campaign_id = c.id AND de.event_type = 'complaint'
			  AND de.created_at > NOW() - INTERVAL '30 days'
		) cx ON true
		LEFT JOIN LATERAL (
			SELECT
				COUNT(*) AS total,
				COUNT(*) FILTER (WHERE NOT EXISTS (
					SELECT 1 FROM campaign_contact_progress p
					WHERE p.campaign_id = c.id AND p.contact_id = cl.contact_id AND p.sent_at IS NOT NULL
					  AND ` + progressIsEmailStep("p") + `
				)) AS remaining
			FROM campaign_leads cl WHERE cl.campaign_id = c.id
		) l ON true
		WHERE c.organization_id = $1
		  AND c.status IN ('active', 'paused', 'draft')
		ORDER BY c.created_at DESC
		LIMIT 200`

	rows, err := r.db.Query(ctx, query, orgID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := []AdvisorCampaign{}
	for rows.Next() {
		var c AdvisorCampaign
		if err := rows.Scan(
			&c.ID, &c.Name, &c.Status,
			&c.DailyLimit, &c.OpenTracking, &c.LinkTracking, &c.UnsubscribeHeader,
			&c.StopOnReply, &c.TextOnly,
			&c.Timezone, &c.Days, &c.StartTime, &c.EndTime, &c.ScheduleWindows,
			&c.SenderStrategy, &c.RotationMode, &c.ESPMatchMode,
			&c.RampEnabled, &c.RampStart, &c.RampCeiling,
			&c.TrackingDomain, &c.TrackingDomainVerified,
			&c.CreatedAt, &c.LastStatusChangeAt,
			&c.SenderCount, &c.SenderCapacity, &c.PickedSenders, &c.SenderTags, &c.StepCount, &c.EmailStepCount, &c.VariantCount,
			&c.Sent, &c.Opened, &c.Clicked, &c.Replied, &c.Bounced, &c.Complaints,
			&c.LeadsTotal, &c.LeadsRemaining,
		); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

func (r *advisorRepository) loadSteps(ctx context.Context, orgID uuid.UUID) ([]AdvisorStep, error) {
	query := `
		SELECT
			s.id, s.campaign_id, s.name, s."position", COALESCE(s.kind, 'email'), s.wait_after,
			s.subject, s.body_plain, s.body_html, s.thread_reply,
			COALESCE(f.sent, 0), COALESCE(f.opened, 0), COALESCE(f.replied, 0), COALESCE(f.bounced, 0)
		FROM sequences s
		JOIN campaigns c ON c.id = s.campaign_id
		LEFT JOIN LATERAL (
			SELECT
				COUNT(*) FILTER (WHERE ccp.sent_at IS NOT NULL)    AS sent,
				COUNT(*) FILTER (WHERE ccp.opened_at IS NOT NULL)  AS opened,
				COUNT(*) FILTER (WHERE ccp.replied_at IS NOT NULL) AS replied,
				COUNT(*) FILTER (WHERE ccp.bounced_at IS NOT NULL) AS bounced
			FROM campaign_contact_progress ccp
			WHERE ccp.sequence_id = s.id
			  AND ccp.sent_at > NOW() - INTERVAL '30 days'
		) f ON true
		WHERE c.organization_id = $1
		  AND c.status IN ('active', 'paused', 'draft')
		ORDER BY s.campaign_id, s."position", s.created_at
		LIMIT 2000`

	rows, err := r.db.Query(ctx, query, orgID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := []AdvisorStep{}
	for rows.Next() {
		var s AdvisorStep
		if err := rows.Scan(
			&s.ID, &s.CampaignID, &s.Name, &s.Position, &s.Kind, &s.WaitAfter,
			&s.Subject, &s.BodyPlain, &s.BodyHTML, &s.ThreadReply,
			&s.Sent, &s.Opened, &s.Replied, &s.Bounced,
		); err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	return out, rows.Err()
}

// freeMailDomains are the consumer mailbox providers. A cold B2B list that is
// mostly these is usually scraped rather than sourced, and both reply rate and
// complaint rate reflect that.
const freeMailDomainsSQL = `'gmail.com','yahoo.com','hotmail.com','outlook.com','aol.com','icloud.com','gmx.com','proton.me','protonmail.com','mail.com','yandex.com','live.com','msn.com'`

// rolePrefixes are the shared-inbox local parts.
const rolePrefixesSQL = `'info','sales','support','contact','admin','hello','help','office','team','billing','careers','jobs','marketing','noreply','no-reply','webmaster','enquiries','enquiry','postmaster','abuse'`

func (r *advisorRepository) loadListStats(ctx context.Context, orgID uuid.UUID) (map[uuid.UUID]AdvisorListStats, error) {
	query := `
		SELECT
			cl.campaign_id,
			COUNT(*) AS total,
			COUNT(*) FILTER (WHERE split_part(lower(ct.email), '@', 1) IN (` + rolePrefixesSQL + `)) AS role_addresses,
			COUNT(*) FILTER (WHERE split_part(lower(ct.email), '@', 2) IN (` + freeMailDomainsSQL + `)) AS free_mail,
			COUNT(*) FILTER (WHERE recipient_suppressed($1, ct.email)) AS suppressed,
			COUNT(*) FILTER (WHERE ct.subscribed IS FALSE) AS unsubscribed,
			COUNT(*) FILTER (WHERE btrim(ct.first_name) = '') AS missing_first_name
		FROM campaign_leads cl
		JOIN contacts ct ON ct.id = cl.contact_id
		JOIN campaigns c ON c.id = cl.campaign_id
		WHERE c.organization_id = $1 AND c.status IN ('active', 'paused', 'draft')
		GROUP BY cl.campaign_id`

	rows, err := r.db.Query(ctx, query, orgID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := map[uuid.UUID]AdvisorListStats{}
	for rows.Next() {
		var s AdvisorListStats
		if err := rows.Scan(&s.CampaignID, &s.Total, &s.RoleAddresses, &s.FreeMail,
			&s.Suppressed, &s.Unsubscribed, &s.MissingFirstName); err != nil {
			return nil, err
		}
		out[s.CampaignID] = s
	}
	return out, rows.Err()
}

func (r *advisorRepository) loadOrgStats(ctx context.Context, orgID uuid.UUID) (AdvisorOrgStats, error) {
	var s AdvisorOrgStats
	query := `
		SELECT
			(SELECT COUNT(*) FROM email_accounts WHERE organization_id = $1),
			(SELECT COUNT(*) FROM email_accounts WHERE organization_id = $1 AND status = 'active'),
			(SELECT COUNT(*) FROM campaigns WHERE organization_id = $1 AND status = 'active'),
			(SELECT COUNT(*) FROM suppressed_recipients
			 WHERE organization_id = $1 AND (expires_at IS NULL OR expires_at > NOW())),
			(SELECT COUNT(*) FROM (
				SELECT cl.contact_id
				FROM campaign_leads cl
				JOIN campaigns c ON c.id = cl.campaign_id
				WHERE c.organization_id = $1 AND c.status = 'active'
				GROUP BY cl.contact_id
				HAVING COUNT(DISTINCT cl.campaign_id) > 1
			) dupes)`
	err := r.db.QueryRow(ctx, query, orgID).Scan(
		&s.Mailboxes, &s.ActiveMailboxes, &s.RunningCampaigns, &s.SuppressedTotal, &s.DuplicateContacts,
	)
	return s, err
}
