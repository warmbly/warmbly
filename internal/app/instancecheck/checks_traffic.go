package instancecheck

import (
	"context"
	"fmt"
	"time"

	"github.com/warmbly/warmbly/internal/config"
)

const docsHealthTraffic = "/development/instance-health/#sending-and-sync"

// Some mailboxes are always broken on a large instance, so these checks read shares, never raw counts.
const (
	// syncAbandonedAfter drops a mailbox nobody has fixed for this long out of the comparison.
	syncAbandonedAfter = 7 * 24 * time.Hour

	trafficMinStopped    = 10 // stopped mailboxes below this are individual problems
	trafficMinFailed     = 50 // failed sends in the window below this are individual problems
	syncStoppedPercent   = 10 // of all recently syncing mailboxes
	sendFailedPercent    = 20 // of all answered sends
	trafficGroupPercent  = 50 // of one worker's or one provider's share
	trafficSeverePercent = 50 // instance-wide share that is an error
	syncSmallInstanceMin = 3  // a small instance reports only when every mailbox stopped
)

func trafficChecks() []check {
	return []check{
		{id: "mailboxes_stopped_syncing", run: checkMailboxesStoppedSyncing},
		{id: "sends_failing", run: checkSendsFailing},
	}
}

// trafficGroup is one slice of the traffic: the whole instance, a worker or a mail provider.
type trafficGroup struct {
	kind        string // "all", "worker" or "provider"
	name        string
	total       int
	bad         int
	badOrgs     int
	instanceOrg int
}

func (g trafficGroup) atLeast(percent int) bool {
	return g.total > 0 && g.bad*100 >= g.total*percent
}

func (g trafficGroup) percent() int {
	if g.total == 0 {
		return 0
	}
	return g.bad * 100 / g.total
}

// shared reports whether the trouble reaches past one customer, which a single-workspace instance cannot show.
func (g trafficGroup) shared() bool { return g.badOrgs > 1 || g.instanceOrg == 1 }

// syncStopped reports whether a slice has lost enough mailboxes to be one shared fault.
func syncStopped(g trafficGroup) bool {
	if !g.shared() {
		return false
	}
	if g.kind == "all" {
		return g.bad >= trafficMinStopped && g.atLeast(syncStoppedPercent) ||
			g.total >= syncSmallInstanceMin && g.bad == g.total
	}
	return g.bad >= trafficMinStopped && g.atLeast(trafficGroupPercent)
}

// sendsFailing reports whether a slice is failing enough sends to be one shared fault.
func sendsFailing(g trafficGroup) bool {
	if g.bad < trafficMinFailed {
		return false
	}
	if g.kind == "all" {
		return g.atLeast(sendFailedPercent)
	}
	return g.atLeast(trafficGroupPercent)
}

// worstGroup picks the instance-wide group when it breaches, otherwise the breaching slice that lost the most.
func worstGroup(groups []trafficGroup, breached func(trafficGroup) bool) *trafficGroup {
	var worst *trafficGroup
	for i := range groups {
		g := &groups[i]
		if !breached(*g) {
			continue
		}
		if g.kind == "all" {
			return g
		}
		if worst == nil || g.bad > worst.bad {
			worst = g
		}
	}
	return worst
}

func (g trafficGroup) severity() Severity {
	if g.kind == "all" && g.atLeast(trafficSeverePercent) {
		return SeverityError
	}
	return SeverityWarning
}

// where names the slice inside a sentence; empty for the whole instance.
func (g trafficGroup) where() string {
	switch g.kind {
	case "worker":
		return " on worker " + g.name
	case "provider":
		return " at " + g.name
	}
	return ""
}

func (g trafficGroup) target() string {
	if g.kind == "all" {
		return ""
	}
	return g.name
}

func trafficGroups(ctx context.Context, d Deps, query string, args ...any) ([]trafficGroup, error) {
	rows, err := d.DB.Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []trafficGroup
	for rows.Next() {
		var g trafficGroup
		if err := rows.Scan(&g.kind, &g.name, &g.total, &g.bad, &g.badOrgs, &g.instanceOrg); err != nil {
			return nil, err
		}
		out = append(out, g)
	}
	return out, rows.Err()
}

// syncStaleAfter falls back to the slowest cadence an operator can set, so an unwired caller never reports early.
func syncStaleAfter(ctx context.Context, d Deps) time.Duration {
	if d.SyncStaleAfter != nil {
		if v := d.SyncStaleAfter(ctx); v > 0 {
			return v
		}
	}
	return 2 * config.SyncFullCheckMinutesCeiling * time.Minute
}

func checkMailboxesStoppedSyncing(ctx context.Context, d Deps, _ Input) *Finding {
	if d.DB == nil {
		return nil
	}
	stale := syncStaleAfter(ctx, d)
	groups, err := trafficGroups(ctx, d, `
		WITH m AS (
			SELECT e.organization_id, e.worker_id,
			       COALESCE(NULLIF(e.mail_host, ''), e.provider::text) AS host,
			       s.last_synced_at < now() - make_interval(secs => $1) AS stopped
			FROM email_sync_state s
			JOIN email_accounts e ON e.id = s.email_id
			WHERE e.status = 'active'
			  AND e.worker_id IS NOT NULL
			  AND e.provider::text IN ('gmail', 'outlook', 'smtp_imap')
			  AND s.last_synced_at > now() - make_interval(secs => $2)
			  AND (s.throttled_until IS NULL OR s.throttled_until <= now())
		), g AS (
			SELECT CASE WHEN GROUPING(worker_id) = 0 THEN 'worker' WHEN GROUPING(host) = 0 THEN 'provider' ELSE 'all' END AS kind,
			       worker_id, host,
			       count(*) AS total,
			       count(*) FILTER (WHERE stopped) AS bad,
			       count(DISTINCT organization_id) FILTER (WHERE stopped) AS bad_orgs
			FROM m
			GROUP BY GROUPING SETS ((), (worker_id), (host))
		)
		SELECT g.kind, COALESCE(NULLIF(n.name, ''), g.worker_id::text, g.host, ''), g.total, g.bad, g.bad_orgs,
		       (SELECT count(*) FROM (SELECT 1 FROM organizations LIMIT 2) o)
		FROM g LEFT JOIN fleet_nodes n ON n.id = g.worker_id
		WHERE g.bad > 0
	`, stale.Seconds(), syncAbandonedAfter.Seconds())
	if err != nil {
		return nil
	}
	g := worstGroup(groups, syncStopped)
	if g == nil {
		return nil
	}
	f := result(CategoryWorkers, g.severity(), "Many mailboxes stopped syncing",
		fmt.Sprintf("%d of %d mailboxes%s (%d%%) that synced within the last 7 days have not synced for over %s, across %s. "+
			"Replies to them are not arriving. So many at once points at a worker, the event bus or a provider rather than at the mailboxes: "+
			"check the workers under Fleet and their logs.",
			g.bad, g.total, g.where(), g.percent(), humanizeDuration(stale), plural(g.badOrgs, "workspace", "workspaces")),
		docsHealthTraffic)
	f.Target = g.target()
	return f
}

// checkSendsFailing counts outcomes, so a send in progress is not a failure. It reads worker counters because tasks has no index for this.
func checkSendsFailing(ctx context.Context, d Deps, _ Input) *Finding {
	if d.DB == nil {
		return nil
	}
	groups, err := trafficGroups(ctx, d, `
		WITH g AS (
			SELECT CASE WHEN GROUPING(worker_id) = 0 THEN 'worker' ELSE 'all' END AS kind,
			       worker_id,
			       sum(sends_succeeded + bounces_hard + bounces_soft + auth_errors + rate_limit_errors)::bigint AS total,
			       sum(bounces_hard + bounces_soft + auth_errors + rate_limit_errors)::bigint AS bad
			FROM worker_health_samples
			WHERE observed_at > now() - interval '1 hour'
			GROUP BY GROUPING SETS ((), (worker_id))
		)
		SELECT g.kind, COALESCE(NULLIF(n.name, ''), g.worker_id::text, ''), g.total, g.bad, 0, 0
		FROM g LEFT JOIN fleet_nodes n ON n.id = g.worker_id
		WHERE g.bad > 0
	`)
	if err != nil {
		return nil
	}
	g := worstGroup(groups, sendsFailing)
	if g == nil {
		return nil
	}
	f := result(CategoryWorkers, g.severity(), "Many sends are failing",
		fmt.Sprintf("%d of %d sends%s (%d%%) failed in the last hour. "+
			"So many at once points at a worker's network, sign-in or a provider refusing mail rather than at one mailbox: "+
			"check Sends > Failures and the worker logs.",
			g.bad, g.total, g.where(), g.percent()),
		docsHealthTraffic)
	f.Target = g.target()
	return f
}
