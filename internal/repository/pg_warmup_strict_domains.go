package repository

import (
	"context"
	"fmt"

	"github.com/warmbly/warmbly/internal/config"
)

// strictFilterSQL holds for an email_accounts alias on a domain whose own
// filter is out of line with its provider, as the health sweep last measured.
func strictFilterSQL(alias string) string {
	return fmt.Sprintf(`EXISTS (SELECT 1 FROM warmup_strict_domains wsd WHERE wsd.domain = lower(split_part(%s.email, '@', 2)))`, alias)
}

// judgedRecipientSQL holds for a recipient whose verdict counts for or against
// a sender: at Google, Microsoft or Yahoo, and not behind a strict filter.
func judgedRecipientSQL(alias string) string {
	return `(` + recipientGroupSQL(alias) + ` <> 'other' AND NOT ` + strictFilterSQL(alias) + `)`
}

// rampRecipientSQL is judgedRecipientSQL for a landing at a time: one from
// before the domain was listed still counts, so holds a mailbox already served
// stay and its volume does not jump the day a domain is listed.
func rampRecipientSQL(alias, at string) string {
	return fmt.Sprintf(`(%[1]s <> 'other' AND NOT EXISTS (SELECT 1 FROM warmup_strict_domains wsd
		WHERE wsd.domain = lower(split_part(%[2]s.email, '@', 2)) AND wsd.since <= %[3]s))`, recipientGroupSQL(alias), alias, at)
}

// refreshStrictDomainsSQL compares each domain's junk with what the same
// senders had junked at the provider's other domains. Free addresses are the
// provider's own filter and are never listed. A listed domain is held to the
// lower exit line.
var refreshStrictDomainsSQL = fmt.Sprintf(`
	WITH seen AS (
		SELECT wr.sender_account_id AS sender, snd.organization_id AS org, %[1]s AS grp,
			lower(split_part(rec.email, '@', 2)) AS domain, %[2]s AS consumer,
			(wr.first_landing = 'spam' OR wr.landed_spam) AS spam
		FROM warmup_received wr
		JOIN email_accounts rec ON rec.id = wr.email_account_id
		JOIN email_accounts snd ON snd.id = wr.sender_account_id
		WHERE wr.created_at >= now() - interval '7 days' AND wr.message_id <> ''
		  AND (wr.first_landing IN ('inbox','tabs','spam') OR wr.landed_spam)
		  AND snd.organization_id IS DISTINCT FROM rec.organization_id
		  AND %[1]s <> 'other' AND %[3]s
	), pair AS (
		SELECT sender, org, grp, domain, consumer, COUNT(*) AS n, COUNT(*) FILTER (WHERE spam) AS k
		FROM seen GROUP BY 1, 2, 3, 4, 5
	), sender AS (
		SELECT sender, grp, SUM(n) AS n, SUM(k) AS k FROM pair GROUP BY 1, 2
	), measured AS (
		SELECT DISTINCT ON (domain) * FROM (
			SELECT p.domain, p.grp, SUM(p.n) AS n, SUM(p.k) AS k,
				SUM(p.n * (s.k - p.k)::numeric / (s.n - p.n)) AS expected, COUNT(DISTINCT p.org) AS orgs
			FROM pair p JOIN sender s USING (sender, grp)
			WHERE NOT p.consumer AND s.n > p.n
			GROUP BY 1, 2
		) d ORDER BY domain, n DESC
	), strict AS (
		SELECT m.* FROM measured m
		LEFT JOIN warmup_strict_domains cur ON cur.domain = m.domain
		WHERE m.n >= %[4]d AND m.orgs >= %[5]d
		  AND m.k * 100 >= m.n * CASE WHEN cur.domain IS NULL THEN %[6]d ELSE %[7]d END
		  AND m.k >= m.expected * CASE WHEN cur.domain IS NULL THEN %[8]d ELSE %[9]d END
	), dropped AS (
		DELETE FROM warmup_strict_domains WHERE domain NOT IN (SELECT domain FROM strict)
	)
	INSERT INTO warmup_strict_domains (domain, recipient_group, delivered, spam, expected_spam)
	SELECT domain, grp, n, k, expected FROM strict
	ON CONFLICT (domain) DO UPDATE SET recipient_group = EXCLUDED.recipient_group, delivered = EXCLUDED.delivered,
		spam = EXCLUDED.spam, expected_spam = EXCLUDED.expected_spam, evaluated_at = now()`,
	recipientGroupSQL("rec"), consumerAddressSQL("rec"), trustedReporterSQL("rec.id"),
	config.WarmupStrictDomainMinDelivered, config.WarmupStrictDomainMinSenderOrgs,
	config.WarmupStrictDomainEnterPercent, config.WarmupStrictDomainExitPercent,
	config.WarmupStrictDomainEnterRatio, config.WarmupStrictDomainExitRatio)

// RefreshStrictDomains re-measures which recipient domains filter far harder
// than their provider and returns how many there are.
func (r *warmupRepository) RefreshStrictDomains(ctx context.Context) (int64, error) {
	tag, err := resultDB(ctx, r.db).Exec(ctx, refreshStrictDomainsSQL)
	if err != nil {
		return 0, err
	}
	return tag.RowsAffected(), nil
}
