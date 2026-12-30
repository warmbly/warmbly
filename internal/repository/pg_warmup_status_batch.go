package repository

import (
	"context"
	"math"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
)

// The batched forms of the per-mailbox reads a status page needs, so a page
// costs a fixed number of round trips instead of several per mailbox. Each
// matches its single-mailbox form row for row.

// GetPartnerDiversityForAccounts is GetPartnerDiversity over a set; every
// requested id is present, zero when nothing falls in the window.
func (r *warmupRepository) GetPartnerDiversityForAccounts(ctx context.Context, accountIDs []uuid.UUID, since time.Time) (map[uuid.UUID]WarmupPartnerDiversity, error) {
	out := make(map[uuid.UUID]WarmupPartnerDiversity, len(accountIDs))
	if len(accountIDs) == 0 {
		return out, nil
	}
	for _, id := range accountIDs {
		out[id] = WarmupPartnerDiversity{}
	}
	rows, err := resultDB(ctx, r.db).Query(ctx, `
		SELECT wt.sender_account_id,
			COUNT(DISTINCT wt.recipient_account_id),
			COUNT(DISTINCT lower(split_part(ea.email, '@', 2))),
			COUNT(DISTINCT ea.organization_id)
		FROM warmup_tokens wt
		JOIN tasks t ON t.id = wt.task_id
		JOIN email_accounts ea ON ea.id = wt.recipient_account_id
		WHERE wt.sender_account_id = ANY($1::uuid[])
		  AND wt.created_at >= $2
		  AND t.status = 'completed'
		  AND wt.sent_message_id <> ''
		GROUP BY 1`, accountIDs, since)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var id uuid.UUID
		var d WarmupPartnerDiversity
		if err := rows.Scan(&id, &d.Mailboxes, &d.Domains, &d.Organizations); err != nil {
			rows.Close()
			return nil, err
		}
		out[id] = d
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}
	rows, err = resultDB(ctx, r.db).Query(ctx, `
		SELECT email_account_id, COUNT(*), COUNT(DISTINCT sender_account_id)
		FROM warmup_received
		WHERE email_account_id = ANY($1::uuid[])
		  AND created_at >= $2
		GROUP BY 1`, accountIDs, since)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var received, senders int
		if err := rows.Scan(&id, &received, &senders); err != nil {
			return nil, err
		}
		d := out[id]
		d.Received, d.Senders = received, senders
		out[id] = d
	}
	return out, rows.Err()
}

// GetCloudStandings is GetCloudStanding over a set; a mailbox Warmbly Cloud
// does not warm is absent.
func (r *warmupRepository) GetCloudStandings(ctx context.Context, accountIDs []uuid.UUID) (map[uuid.UUID]*models.WarmupHealthInfo, error) {
	out := make(map[uuid.UUID]*models.WarmupHealthInfo)
	if len(accountIDs) == 0 {
		return out, nil
	}
	rows, err := resultDB(ctx, r.db).Query(ctx,
		`SELECT `+cloudLinkMailboxColumns+` FROM cloud_link_mailboxes WHERE email_account_id = ANY($1::uuid[])`, accountIDs)
	if err != nil {
		return nil, err
	}
	linked := make(map[uuid.UUID]*models.CloudLinkMailbox)
	for rows.Next() {
		m, err := scanCloudLinkMailbox(rows)
		if err != nil {
			rows.Close()
			return nil, err
		}
		linked[m.EmailAccountID] = m
	}
	rows.Close()
	if err := rows.Err(); err != nil || len(linked) == 0 {
		return out, err
	}
	return cloudStatuses(ctx, resultDB(ctx, r.db), linked)
}

// rampHoldsSQL keeps a big-three landing only when the window ending at it
// has enough of them, at enough of a share of that window's big-three
// deliveries, and returns both counts for the pool comparison. $1 accounts,
// $2 since, $3 window hours, $4 count, $5 percent.
var rampHoldsSQL = `
		WITH p AS (
			SELECT account_id, created_at, n
			FROM (
				SELECT sr.reported_account_id AS account_id, sr.created_at,
					COUNT(*) OVER (PARTITION BY sr.reported_account_id ORDER BY sr.created_at
						RANGE BETWEEN make_interval(hours => $3::int) PRECEDING AND CURRENT ROW) AS n
				FROM warmup_spam_reports sr
				WHERE sr.reported_account_id = ANY($1::uuid[])
				  AND sr.report_type = 'spam_placement'
				  AND sr.created_at >= $2::timestamptz - make_interval(hours => $3::int)
				  AND ` + majorRecipientSQL + `
			) c
			WHERE created_at >= $2::timestamptz AND n >= $4::int
		)
		SELECT p.account_id, p.created_at, p.n, d.n
		FROM p
		CROSS JOIN LATERAL (
			SELECT COUNT(*) AS n
			FROM warmup_received wr
			JOIN email_accounts rec ON rec.id = wr.email_account_id
			WHERE wr.sender_account_id = p.account_id
			  AND wr.created_at > p.created_at - make_interval(hours => $3::int) AND wr.created_at <= p.created_at
			  AND wr.message_id <> ''
			  AND ` + rampRecipientSQL("rec", "wr.created_at") + `
			  AND ` + trustedReporterSQL("wr.email_account_id") + `
			  AND (wr.first_landing IN ('inbox','tabs','spam') OR wr.landed_spam)
		) d
		WHERE p.n * 100 >= $5::int * d.n
		ORDER BY p.account_id, p.created_at`

// RampHoldsSinceForAccounts is RampHoldsSince over a set; every requested id
// is present, empty when it has none.
func (r *warmupRepository) RampHoldsSinceForAccounts(ctx context.Context, accountIDs []uuid.UUID, since time.Time) (map[uuid.UUID][]time.Time, error) {
	out := make(map[uuid.UUID][]time.Time, len(accountIDs))
	if len(accountIDs) == 0 {
		return out, nil
	}
	for _, id := range accountIDs {
		out[id] = nil
	}
	db := resultDB(ctx, r.db)
	// An unread pool has no rate, so holds measures against the watch line.
	pool, _ := r.poolPlacement.get(ctx, db)
	rows, err := db.Query(ctx, rampHoldsSQL,
		accountIDs, since, config.WarmupRampHoldWindowHours, config.WarmupRampHoldMinPlacements, config.WarmupRampHoldRatePercent)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var at time.Time
		var spam, delivered int
		if err := rows.Scan(&id, &at, &spam, &delivered); err != nil {
			return nil, err
		}
		if !pool.holds(at, spam, delivered) {
			continue
		}
		out[id] = append(out[id], at)
	}
	return out, rows.Err()
}

// poolPlacementTTL bounds how stale the pool's hourly big-three counts are;
// a hold compares against three days of them, so minutes do not matter.
const poolPlacementTTL = 15 * time.Minute

// poolPlacementDays covers the ramp's 60-day lookback plus one window.
const poolPlacementDays = 63

// poolPlacementHours is the pool's big-three deliveries and spam landings by
// hour (Unix seconds / 3600), from trusted reporters only.
type poolPlacementHours map[int64][2]int

var poolPlacementSQL = `
		WITH rec AS (
			SELECT rec.id, rec.email, rec.provider, rec.mail_host FROM email_accounts rec
			WHERE ` + recipientGroupSQL("rec") + ` <> 'other' AND ` + trustedReporterSQL("rec.id") + `
		), d AS (
			SELECT date_trunc('hour', wr.created_at) AS h, COUNT(*) AS n
			FROM warmup_received wr JOIN rec ON rec.id = wr.email_account_id
			WHERE wr.created_at >= now() - make_interval(days => $1::int) AND wr.message_id <> ''
			  AND (wr.first_landing IN ('inbox','tabs','spam') OR wr.landed_spam)
			  AND ` + rampRecipientSQL("rec", "wr.created_at") + `
			GROUP BY 1
		), s AS (
			SELECT date_trunc('hour', sr.created_at) AS h, COUNT(*) AS n
			FROM warmup_spam_reports sr JOIN rec ON rec.id = sr.reporter_account_id
			WHERE sr.created_at >= now() - make_interval(days => $1::int) AND sr.report_type = 'spam_placement'
			  AND ` + rampRecipientSQL("rec", reportArrivalSQL) + `
			GROUP BY 1
		)
		SELECT h, COALESCE(d.n, 0), COALESCE(s.n, 0) FROM d FULL JOIN s USING (h)`

func loadPoolPlacement(ctx context.Context, db sendResultDB) (poolPlacementHours, error) {
	rows, err := db.Query(ctx, poolPlacementSQL, poolPlacementDays)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make(poolPlacementHours)
	for rows.Next() {
		var h time.Time
		var delivered, spam int
		if err := rows.Scan(&h, &delivered, &spam); err != nil {
			return nil, err
		}
		out[h.Unix()/3600] = [2]int{delivered, spam}
	}
	return out, rows.Err()
}

// holds reports whether spam landings among delivered are unlikely as chance
// at the pool's rate over the whole hours before the landing, so a later
// refresh cannot add pool events from after it.
func (p poolPlacementHours) holds(at time.Time, spam, delivered int) bool {
	var poolDelivered, poolSpam int
	end := at.Unix() / 3600
	for h := end - config.WarmupRampHoldWindowHours; h < end; h++ {
		poolDelivered += p[h][0]
		poolSpam += p[h][1]
	}
	rate := float64(config.WarmupRampHoldRatePercent) / 100
	if poolDelivered >= config.WarmupRampHoldPoolMinDeliveries {
		rate = float64(poolSpam) / float64(poolDelivered)
	}
	return binomialTail(spam, delivered, rate) < config.WarmupRampHoldSignificance
}

// binomialTail is P(X >= k) for X ~ Binomial(n, p).
func binomialTail(k, n int, p float64) float64 {
	switch {
	case k <= 0:
		return 1
	case k > n || p <= 0:
		return 0
	case p >= 1:
		return 1
	}
	lgN, _ := math.Lgamma(float64(n + 1))
	var tail float64
	for i := k; i <= n; i++ {
		lgI, _ := math.Lgamma(float64(i + 1))
		lgR, _ := math.Lgamma(float64(n - i + 1))
		tail += math.Exp(lgN - lgI - lgR + float64(i)*math.Log(p) + float64(n-i)*math.Log1p(-p))
	}
	return tail
}

// SumWarmupSentSinceForAccounts is SumWarmupSentSince over a set; every
// requested id is present.
func (r *warmupRepository) SumWarmupSentSinceForAccounts(ctx context.Context, accountIDs []uuid.UUID, since time.Time) (map[uuid.UUID]int, error) {
	out := make(map[uuid.UUID]int, len(accountIDs))
	if len(accountIDs) == 0 {
		return out, nil
	}
	for _, id := range accountIDs {
		out[id] = 0
	}
	rows, err := resultDB(ctx, r.db).Query(ctx, `
		SELECT email_account_id, COALESCE(SUM(emails_sent), 0)
		FROM warmup_statistics
		WHERE email_account_id = ANY($1::uuid[])
		  AND date >= DATE($2)
		GROUP BY 1`, accountIDs, since)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var total int
		if err := rows.Scan(&id, &total); err != nil {
			return nil, err
		}
		out[id] = total
	}
	return out, rows.Err()
}

const warmupSendFailuresOneSQL = `WHERE ($1::uuid IS NULL OR e.id = $1)`

// warmupSendFailuresManySQL is warmupSendFailuresSQL scoped to a set of mailboxes.
var warmupSendFailuresManySQL = func() string {
	if !strings.Contains(warmupSendFailuresSQL, warmupSendFailuresOneSQL) {
		panic("warmupSendFailuresSQL no longer carries its mailbox predicate")
	}
	return strings.Replace(warmupSendFailuresSQL, warmupSendFailuresOneSQL, `WHERE e.id = ANY($1::uuid[])`, 1)
}()

// LastWarmupSendFailures is LastWarmupSendFailure over a set; a mailbox with
// nothing to report is absent.
func (r *warmupRepository) LastWarmupSendFailures(ctx context.Context, accountIDs []uuid.UUID, since time.Time) (map[uuid.UUID]*models.WarmupSendFailure, error) {
	out := make(map[uuid.UUID]*models.WarmupSendFailure)
	if len(accountIDs) == 0 {
		return out, nil
	}
	rows, err := resultDB(ctx, r.db).Query(ctx, `
		SELECT id, message, at, first_at FROM (`+warmupSendFailuresManySQL+`) f
		WHERE (message LIKE $2 AND first_at <= $3 - INTERVAL '1 hour' AND at > $3 - INTERVAL '1 hour'
		       AND status = 'active' AND warming AND sending)
		   OR (message NOT LIKE $2 AND at >= $4)
	`, accountIDs, mailboxLoadingPattern, time.Now(), since)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var first time.Time
		f := &models.WarmupSendFailure{}
		if err := rows.Scan(&id, &f.Message, &f.At, &first); err != nil {
			return nil, err
		}
		if _, seen := out[id]; seen {
			continue
		}
		if f.Kind = models.WarmupSendFailureKind(f.Message); f.Kind == models.WarmupFailureLoading {
			f.FirstFailureAt = &first
		}
		out[id] = f
	}
	return out, rows.Err()
}

// NextWarmupSends returns each mailbox's earliest pending warmup slot.
func (r *warmupRepository) NextWarmupSends(ctx context.Context, accountIDs []uuid.UUID) (map[uuid.UUID]time.Time, error) {
	out := make(map[uuid.UUID]time.Time)
	if len(accountIDs) == 0 {
		return out, nil
	}
	rows, err := resultDB(ctx, r.db).Query(ctx, `
		SELECT email_account_id, MIN(scheduled_at) FROM tasks
		WHERE email_account_id = ANY($1) AND task_type = 'warmup' AND status = 'pending' AND scheduled_at IS NOT NULL
		GROUP BY email_account_id
	`, accountIDs)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var at time.Time
		if err := rows.Scan(&id, &at); err != nil {
			return nil, err
		}
		out[id] = at
	}
	return out, rows.Err()
}
