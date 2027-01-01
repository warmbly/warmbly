package repository

import (
	"cmp"
	"context"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/models"
)

const (
	acquisitionRowLimit    = 20
	acquisitionRecentLimit = 25
	// acquisitionChannelFilter narrows to a whole channel instead of one source.
	acquisitionChannelFilter = "channel:"
)

// acquisitionSQL reads one row per workspace that signed up since $1, pays now,
// started paying since $1 or cancelled since $1. $2 is the start of the window:
// only its signups need the steps after signup. Agency plans are counted on their
// owner's first workspace.
const acquisitionSQL = `
	SELECT o.id, o.name, o.created_at,
	       COALESCE(a.utm_source, ''), COALESCE(a.utm_medium, ''), COALESCE(a.utm_campaign, ''),
	       COALESCE(a.referrer_host, ''), COALESCE(a.landing_path, ''),
	       COALESCE(u.referral_source, ''), COALESCE(u.job_role, ''), COALESCE(u.team_size, ''),
	       EXISTS (SELECT 1 FROM organizations e
	               WHERE e.owner_user_id = o.owner_user_id AND (e.created_at, e.id) < (o.created_at, o.id))
	         OR EXISTS (SELECT 1 FROM organization_members m
	               WHERE m.user_id = o.owner_user_id AND m.organization_id <> o.id AND m.accepted_at < o.created_at),
	       CASE
	           WHEN po.id IS NOT NULL THEN 'platform'
	           WHEN s.managed_by_agency_id IS NOT NULL THEN 'agency_client'
	           WHEN EXISTS (SELECT 1 FROM referral_attributions ra WHERE ra.invitee_org_id = o.id) THEN 'customer_referral'
	           WHEN EXISTS (SELECT 1 FROM organization_tolt_referrals t WHERE t.organization_id = o.id)
	             OR EXISTS (SELECT 1 FROM organization_dub_clicks d WHERE d.organization_id = o.id)
	             OR EXISTS (SELECT 1 FROM organization_partner_referrals d WHERE d.organization_id = o.id) THEN 'partner_link'
	           ELSE ''
	       END,
	       o.created_at >= $2 AND EXISTS (SELECT 1 FROM email_accounts ea WHERE ea.organization_id = o.id),
	       o.created_at >= $2 AND EXISTS (
	           SELECT 1 FROM campaigns c JOIN campaign_daily_sends ds ON ds.campaign_id = c.id
	           WHERE c.organization_id = o.id AND ds.emails_sent > 0),
	       COALESCE(sp.paying, false) OR COALESCE(g.paying, false),
	       COALESCE(CASE WHEN g.paying THEN g.plan END, CASE WHEN sp.paying THEN p.name END, ''),
	       (CASE WHEN sp.paying THEN sp.cents ELSE 0 END + CASE WHEN g.paying THEN g.cents ELSE 0 END)::bigint,
	       LEAST(s.first_paid_at, g.first_paid_at),
	       CASE WHEN s.status = 'canceled' AND s.stripe_subscription_id IS NOT NULL THEN s.canceled_at END,
	       COALESCE(s.free_trial_ends_at > now() AND s.stripe_subscription_id IS NULL AND s.managed_at IS NULL
	           AND s.status NOT IN ('canceled', 'incomplete_expired'), false)
	FROM organizations o
	LEFT JOIN users u ON u.id = o.owner_user_id
	LEFT JOIN organization_acquisition a ON a.organization_id = o.id
	LEFT JOIN partner_organizations po ON po.organization_id = o.id
	LEFT JOIN subscriptions s ON s.organization_id = o.id
	LEFT JOIN plans p ON p.id = s.plan_id
	LEFT JOIN LATERAL (
	    SELECT s.stripe_subscription_id IS NOT NULL AND s.status IN ('active', 'past_due') AS paying,
	           round(100 * CASE WHEN p.duration_id = (SELECT id FROM durations WHERE title = 'year') THEN p.price / 12
	               WHEN s.current_period_end - s.current_period_start > interval '45 days'
	               THEN COALESCE(p.price_yearly / 12, p.price) ELSE p.price END) AS cents
	) sp ON true
	LEFT JOIN LATERAL (
	    SELECT bool_or(a.paying) AS paying, min(a.first_paid_at) AS first_paid_at,
	           COALESCE(sum(a.cents) FILTER (WHERE a.paying), 0) AS cents,
	           (array_agg(a.plan ORDER BY a.cents DESC) FILTER (WHERE a.paying))[1] AS plan
	    FROM (SELECT ag.status IN ('active', 'past_due') AS paying, gp.name AS plan, ag.first_paid_at,
	           COALESCE(round(100 * CASE WHEN gp.duration_id = (SELECT id FROM durations WHERE title = 'year') THEN gp.price / 12
	               WHEN ag.current_period_end - ag.current_period_start > interval '45 days'
	               THEN COALESCE(gp.price_yearly / 12, gp.price) ELSE gp.price END), 0) AS cents
	    FROM agencies ag LEFT JOIN plans gp ON gp.id = ag.plan_id
	    WHERE ag.owner_user_id = o.owner_user_id AND ag.stripe_subscription_id IS NOT NULL
	      AND o.id = (SELECT f.id FROM organizations f WHERE f.owner_user_id = o.owner_user_id ORDER BY f.created_at, f.id LIMIT 1)) a
	) g ON true
	WHERE (o.created_at >= $1 OR sp.paying OR g.paying OR s.first_paid_at >= $1 OR g.first_paid_at >= $1
	       OR (s.status = 'canceled' AND s.canceled_at >= $1)
	       OR (s.free_trial_ends_at > now() AND s.stripe_subscription_id IS NULL))
	  AND COALESCE(po.mode, 'live') = 'live'
	  AND s.managed_plan_id IS DISTINCT FROM $3`

type acquisitionWorkspace struct {
	models.AdminAcquisitionWorkspace
	facts             models.SignupFacts
	role, teamSize    string
	connected, sent   bool
	canceledAt        *time.Time
	trialing, channel bool
}

func (r *adminInsightRepository) acquisitionWorkspaces(ctx context.Context, since, start time.Time) ([]acquisitionWorkspace, error) {
	rows, err := r.db.Query(ctx, acquisitionSQL, since, start, models.TestPlanID)
	if err != nil {
		return nil, fmt.Errorf("admin insight: acquisition: %w", err)
	}
	defer rows.Close()
	var out []acquisitionWorkspace
	for rows.Next() {
		var w acquisitionWorkspace
		if err := rows.Scan(
			&w.ID, &w.Name, &w.CreatedAt,
			&w.facts.UTMSource, &w.facts.UTMMedium, &w.Campaign,
			&w.facts.ReferrerHost, &w.LandingPath,
			&w.facts.Answer, &w.role, &w.teamSize,
			&w.facts.ExistingUser, &w.facts.Origin,
			&w.connected, &w.sent,
			&w.Paying, &w.Plan, &w.MRRCents, &w.FirstPaidAt, &w.canceledAt, &w.trialing,
		); err != nil {
			return nil, fmt.Errorf("admin insight: acquisition scan: %w", err)
		}
		src := w.facts.Source()
		w.SourceKey, w.SourceLabel, w.Channel, w.Evidence = src.Key, src.Label, src.Channel, src.Evidence
		w.channel = w.facts.UTMSource != "" || w.facts.UTMMedium != ""
		out = append(out, w)
	}
	return out, rows.Err()
}

func (r *adminInsightRepository) Acquisition(ctx context.Context, days int, source string) (*models.AdminAcquisition, error) {
	days = max(days, 1)
	now := time.Now().UTC()
	today := time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, time.UTC)
	start := today.AddDate(0, 0, 1-days)
	// The previous window stops at the same time of day, so a part-finished today compares fairly.
	previousStart, previousEnd := start.AddDate(0, 0, -days), now.AddDate(0, 0, -days)

	var first *time.Time
	if err := r.db.QueryRow(ctx, `SELECT min(created_at) FROM organizations`).Scan(&first); err != nil {
		return nil, fmt.Errorf("admin insight: first workspace: %w", err)
	}
	hasPrevious := first != nil && first.Before(previousStart.AddDate(0, 0, 1))
	if first != nil && first.After(start) {
		f := first.UTC()
		start = time.Date(f.Year(), f.Month(), f.Day(), 0, 0, 0, 0, time.UTC)
	}

	workspaces, err := r.acquisitionWorkspaces(ctx, previousStart, start)
	if err != nil {
		return nil, err
	}

	out := &models.AdminAcquisition{
		Days: days, Source: source,
		Channels: []models.AdminAcquisitionChannel{}, Referrers: []models.AdminAcquisitionReferrer{},
		RecentSignups: []models.AdminAcquisitionWorkspace{}, RecentCustomers: []models.AdminAcquisitionWorkspace{},
	}
	in := func(t *time.Time) bool { return t != nil && !t.Before(start) }
	before := func(t *time.Time) bool { return t != nil && !t.Before(previousStart) && t.Before(previousEnd) }

	// Same predicate the trial expiration job uses, looking forward instead.
	if err := r.db.QueryRow(ctx, `
		SELECT COUNT(*)::int FROM subscriptions
		WHERE free_trial_ends_at BETWEEN now() AND now() + interval '7 days'
		  AND stripe_subscription_id IS NULL
		  AND status NOT IN ('canceled', 'incomplete_expired')
	`).Scan(&out.TrialsExpiring7d); err != nil {
		return nil, fmt.Errorf("admin insight: acquisition trials: %w", err)
	}

	series := newAcquisitionSeries(start, today)
	sources := map[string]*models.AdminAcquisitionSource{}
	plans := map[string]*models.AdminAcquisitionPlan{}
	campaigns, landings, answers, roles, teamSizes := acquisitionTally{}, acquisitionTally{}, acquisitionTally{}, acquisitionTally{}, acquisitionTally{}
	type tag struct{ source, medium string }
	tags, hosts := map[tag]*models.AdminAcquisitionChannel{}, map[string]int{}
	var previousSignups, previousCustomers int
	var daysToPay []float64

	for i := range workspaces {
		w := &workspaces[i]
		signedUp, startedPaying := in(&w.CreatedAt), in(w.FirstPaidAt)

		src := sources[w.SourceKey]
		if src == nil {
			src = &models.AdminAcquisitionSource{Key: w.SourceKey, Label: w.SourceLabel, Channel: w.Channel}
			sources[w.SourceKey] = src
		}
		if signedUp {
			src.Signups++
			src.Answered += count(w.Evidence == models.SignupEvidenceAnswer)
			src.Connected += count(w.connected)
			src.Sent += count(w.sent)
			src.Converted += count(w.Paying)
		}
		if startedPaying {
			src.NewCustomers++
			src.NewMRRCents += w.MRRCents
		}
		if w.Paying {
			src.Customers++
			src.MRRCents += w.MRRCents
		}

		if source != "" && source != w.SourceKey && source != acquisitionChannelFilter+string(w.Channel) {
			continue
		}
		if signedUp {
			out.Signups++
			out.WithChannel += count(w.channel)
			out.Known += count(w.Channel != models.SignupChannelUnknown)
			out.Connected += count(w.connected)
			out.Sent += count(w.sent)
			out.Converted += count(w.Paying)
			series.add(w.CreatedAt, func(p *models.AdminAcquisitionPoint) { p.Signups++ })
			campaigns.add(w.Campaign, w.Paying)
			landings.add(w.LandingPath, w.Paying)
			if !w.facts.ExistingUser {
				answers.add(w.facts.Answer, w.Paying)
				roles.add(w.role, w.Paying)
				teamSizes.add(w.teamSize, w.Paying)
			}
			if w.channel {
				k := tag{w.facts.UTMSource, w.facts.UTMMedium}
				if tags[k] == nil {
					tags[k] = &models.AdminAcquisitionChannel{Source: k.source, Medium: k.medium}
				}
				tags[k].Signups++
				tags[k].Converted += count(w.Paying)
			}
			if w.facts.ReferrerHost != "" {
				hosts[w.facts.ReferrerHost]++
			}
			out.RecentSignups = append(out.RecentSignups, w.AdminAcquisitionWorkspace)
		}
		if startedPaying {
			out.NewCustomers++
			out.NewMRRCents += w.MRRCents
			daysToPay = append(daysToPay, max(0, w.FirstPaidAt.Sub(w.CreatedAt).Hours()/24))
			series.add(*w.FirstPaidAt, func(p *models.AdminAcquisitionPoint) { p.NewCustomers++ })
			out.RecentCustomers = append(out.RecentCustomers, w.AdminAcquisitionWorkspace)
		}
		if w.Paying {
			out.Customers++
			out.MRRCents += w.MRRCents
			out.UndatedCustomers += count(w.FirstPaidAt == nil)
			if plans[w.Plan] == nil {
				plans[w.Plan] = &models.AdminAcquisitionPlan{Plan: w.Plan}
			}
			plans[w.Plan].Customers++
			plans[w.Plan].MRRCents += w.MRRCents
		}
		out.Canceled += count(in(w.canceledAt))
		out.TrialsRunning += count(w.trialing)
		previousSignups += count(before(&w.CreatedAt))
		previousCustomers += count(before(w.FirstPaidAt))
	}

	if hasPrevious {
		out.PreviousSignups, out.PreviousNewCustomers = &previousSignups, &previousCustomers
	}
	if n := len(daysToPay); n > 0 {
		slices.Sort(daysToPay)
		median := (daysToPay[(n-1)/2] + daysToPay[n/2]) / 2
		out.MedianDaysToPay = &median
	}
	out.Bucket, out.Series = series.bucket, series.points
	out.Campaigns, out.LandingPages = campaigns.rows(), landings.rows()
	out.Answers, out.Roles, out.TeamSizes = answers.rows(), roles.rows(), teamSizes.rows()

	out.Sources = make([]models.AdminAcquisitionSource, 0, len(sources))
	for _, s := range sources {
		if s.Signups > 0 || s.NewCustomers > 0 || s.Customers > 0 {
			out.Sources = append(out.Sources, *s)
		}
	}
	slices.SortFunc(out.Sources, func(a, b models.AdminAcquisitionSource) int {
		return cmp.Or(b.Signups-a.Signups, b.NewCustomers-a.NewCustomers, b.Customers-a.Customers, strings.Compare(a.Key, b.Key))
	})
	out.Plans = make([]models.AdminAcquisitionPlan, 0, len(plans))
	for _, p := range plans {
		out.Plans = append(out.Plans, *p)
	}
	slices.SortFunc(out.Plans, func(a, b models.AdminAcquisitionPlan) int {
		return cmp.Or(cmp.Compare(b.MRRCents, a.MRRCents), b.Customers-a.Customers, strings.Compare(a.Plan, b.Plan))
	})
	for _, ch := range tags {
		out.Channels = append(out.Channels, *ch)
	}
	slices.SortFunc(out.Channels, func(a, b models.AdminAcquisitionChannel) int {
		return cmp.Or(b.Signups-a.Signups, strings.Compare(a.Source, b.Source), strings.Compare(a.Medium, b.Medium))
	})
	for host, n := range hosts {
		out.Referrers = append(out.Referrers, models.AdminAcquisitionReferrer{Host: host, Signups: n})
	}
	slices.SortFunc(out.Referrers, func(a, b models.AdminAcquisitionReferrer) int {
		return cmp.Or(b.Signups-a.Signups, strings.Compare(a.Host, b.Host))
	})
	out.Referrers = out.Referrers[:min(len(out.Referrers), 10)]

	out.RecentSignups = newestWorkspaces(out.RecentSignups, func(w models.AdminAcquisitionWorkspace) time.Time { return w.CreatedAt })
	out.RecentCustomers = newestWorkspaces(out.RecentCustomers, func(w models.AdminAcquisitionWorkspace) time.Time { return *w.FirstPaidAt })
	return out, nil
}

func count(b bool) int {
	if b {
		return 1
	}
	return 0
}

func newestWorkspaces(rows []models.AdminAcquisitionWorkspace, at func(models.AdminAcquisitionWorkspace) time.Time) []models.AdminAcquisitionWorkspace {
	slices.SortFunc(rows, func(a, b models.AdminAcquisitionWorkspace) int {
		return cmp.Or(at(b).Compare(at(a)), slices.Compare(uuidBytes(a.ID), uuidBytes(b.ID)))
	})
	return rows[:min(len(rows), acquisitionRecentLimit)]
}

func uuidBytes(id uuid.UUID) []byte { return id[:] }

// acquisitionTally counts signups and conversions per value of one breakdown.
type acquisitionTally map[string]*models.AdminAcquisitionRow

func (t acquisitionTally) add(value string, converted bool) {
	if value == "" {
		return
	}
	if t[value] == nil {
		t[value] = &models.AdminAcquisitionRow{Value: value}
	}
	t[value].Signups++
	t[value].Converted += count(converted)
}

func (t acquisitionTally) rows() []models.AdminAcquisitionRow {
	out := make([]models.AdminAcquisitionRow, 0, len(t))
	for _, row := range t {
		out = append(out, *row)
	}
	slices.SortFunc(out, func(a, b models.AdminAcquisitionRow) int {
		return cmp.Or(b.Signups-a.Signups, b.Converted-a.Converted, strings.Compare(a.Value, b.Value))
	})
	return out[:min(len(out), acquisitionRowLimit)]
}

// acquisitionSeries is every bucket from the start of the window to today, empty ones included.
type acquisitionSeries struct {
	bucket string
	points []models.AdminAcquisitionPoint
	index  map[string]int
}

func newAcquisitionSeries(start, today time.Time) *acquisitionSeries {
	s := &acquisitionSeries{bucket: "day", index: map[string]int{}}
	switch span := today.Sub(start).Hours() / 24; {
	case span > 400:
		s.bucket = "month"
	case span > 92:
		s.bucket = "week"
	}
	for at := s.floor(start); !at.After(today); at = s.next(at) {
		key := at.Format(time.DateOnly)
		s.index[key] = len(s.points)
		s.points = append(s.points, models.AdminAcquisitionPoint{Date: key})
	}
	return s
}

func (s *acquisitionSeries) floor(t time.Time) time.Time {
	t = t.UTC()
	day := time.Date(t.Year(), t.Month(), t.Day(), 0, 0, 0, 0, time.UTC)
	switch s.bucket {
	case "week":
		return day.AddDate(0, 0, -(int(day.Weekday())+6)%7)
	case "month":
		return day.AddDate(0, 0, 1-day.Day())
	}
	return day
}

func (s *acquisitionSeries) next(t time.Time) time.Time {
	switch s.bucket {
	case "week":
		return t.AddDate(0, 0, 7)
	case "month":
		return t.AddDate(0, 1, 0)
	}
	return t.AddDate(0, 0, 1)
}

func (s *acquisitionSeries) add(t time.Time, bump func(*models.AdminAcquisitionPoint)) {
	if i, ok := s.index[s.floor(t).Format(time.DateOnly)]; ok {
		bump(&s.points[i])
	}
}
