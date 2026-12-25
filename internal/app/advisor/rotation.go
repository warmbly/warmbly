package advisor

import (
	"context"
	"fmt"
	"log"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/aitools"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

type notifier interface {
	Notify(context.Context, uuid.UUID, *uuid.UUID, models.NotificationCategory, string, string, string, map[string]any)
}

// WithAutomation connects Advisor to workspace agent policy and notification preferences.
func WithAutomation(p *repository.AgentAutonomyRepository, notifications notifier) Option {
	return func(s *service) { s.policy, s.notifications = p, notifications }
}

// manageRotation only changes an extra cold-send ceiling. The scheduler
// redistributes work over the campaign's existing eligible senders.
func (s *service) manageRotation(ctx context.Context, inv aitools.Invocation, settings *models.AdvisorSettings, snapshot *repository.AdvisorSnapshot, findings []*models.AdvisorFinding) int {
	risks := map[uuid.UUID]*models.AdvisorFinding{}
	for _, f := range findings {
		if f.Status != models.AdvisorStatusOpen || f.EntityID == nil || !f.Severity.AtLeast(models.AdvisorHigh) {
			continue
		}
		switch f.DetectorKey {
		case "mailbox_bounce_rate", "mailbox_complaint_rate", "mailbox_spam_placement":
			if prior := risks[*f.EntityID]; prior == nil || f.Severity.Rank() > prior.Severity.Rank() {
				risks[*f.EntityID] = f
			}
		}
	}

	changes, held, reduced := 0, 0, 0
	for i, m := range snapshot.Mailboxes {
		next, reason, action := rotationLimit(m, risks[m.ID], snapshot.Now)
		if action != "" && changes < models.AutopilotMaxPerRun {
			changed, err := s.repo.SetAdvisorLimit(ctx, repository.AdvisorLimit{
				Org: inv.OrgID, Actor: inv.UserID, Revision: inv.Policy.Revision, SettingsAt: settings.UpdatedAt,
				Mailbox: m, Next: next, Reason: reason, Action: action,
			})
			if err != nil {
				log.Printf("advisor: could not adjust cold limit for mailbox %s: %v", m.ID, err)
			}
			if changed {
				changes++
				m.AdvisorCap = next
				snapshot.Mailboxes[i].AdvisorCap = next
				if s.audit != nil {
					limit := "configured"
					if next != nil {
						limit = fmt.Sprint(*next)
					}
					s.audit.LogAction(ctx, inv.OrgID, inv.UserID, models.AuditActionUpdate, models.AuditEntityEmailAccount,
						&m.ID, "", inv.UserAgent, nil, map[string]string{"advisor_action": action, "reason": reason, "cold_cap": limit})
				}
			}
		}
		if m.AdvisorCap != nil {
			if *m.AdvisorCap == 0 {
				held++
			} else {
				reduced++
			}
		}
	}
	if len(snapshot.Mailboxes) > 0 && (held+reduced+changes > 0 || len(risks) > 0) {
		s.rotationSummary(ctx, inv, snapshot.Now, held, reduced, len(risks))
	}
	return changes
}

func rotationLimit(m repository.AdvisorMailbox, risk *models.AdvisorFinding, now time.Time) (*int, string, string) {
	if m.Status != "active" || m.SendLifecycle != string(models.SendLifecycleActive) || m.CampaignLimit <= 0 {
		return nil, "", ""
	}
	if risk != nil && m.InActiveCampaign {
		limit, action := max(1, m.CampaignLimit/2), "reduce_cold_limit"
		if risk.Severity == models.AdvisorCritical {
			limit, action = 0, "pause_cold_sending"
		}
		if limit >= m.CampaignLimit || m.AdvisorCap != nil && *m.AdvisorCap <= limit {
			return nil, "", ""
		}
		return &limit, risk.DetectorKey, action
	}

	// Never infer recovery from aged-out events, a muted warning, or missing
	// warmup data. Require fresh verified deliveries after each change.
	if risk != nil || m.AdvisorCap == nil || m.AdvisorSince == nil || now.Sub(*m.AdvisorSince) < models.RestProbation ||
		m.PoolBlocked || m.PoolHealth != string(models.WarmupHealthHealthy) || m.AuthState != models.AuthStatePassing ||
		m.UnresolvedErrs != 0 || m.Complaints30d > 0 || rate(m.Bounces30d, m.ColdSent30d) >= bounceRateWarn {
		return nil, "", ""
	}
	freshRate, sample := m.AdvisorPlacement.Judged()
	weekRate, _ := m.WarmupPlacement.Judged()
	if sample < minWarmupDeliveriesForPlacement || freshRate >= spamPlacementWarn || weekRate >= spamPlacementWarn {
		return nil, "", ""
	}
	if *m.AdvisorCap == 0 {
		limit := min(m.CampaignLimit, newMailboxSafeCap)
		return &limit, "recovery", "resume_cold_sending"
	}
	return nil, "recovered", "restore_cold_limit"
}

// One claim per UTC day and actor across replicas, with no paid model call.
func (s *service) rotationSummary(ctx context.Context, inv aitools.Invocation, now time.Time, held, reduced, flagged int) {
	if s.notifications == nil {
		return
	}
	key := uuid.NewSHA1(inv.OrgID, []byte("advisor-summary:"+now.UTC().Format(time.DateOnly)))
	op, claimed, err := s.policy.Claim(ctx, repository.AgentRequest{Org: inv.OrgID, Actor: inv.UserID, Agent: "advisor",
		Tool: "deliverability_summary", Key: key, Fingerprint: key[:], Revision: inv.Policy.Revision})
	if err != nil || !claimed {
		return
	}
	body := fmt.Sprintf("Advisor flagged %d mailboxes for delivery issues. It has paused %d and reduced daily limits on %d. Open Mailboxes to review the details.", flagged, held, reduced)
	s.notifications.Notify(ctx, inv.UserID, &inv.OrgID, models.NotifTeamActivity, "Daily deliverability summary", body, "/app/emails", nil)
	if err := s.policy.Finish(ctx, inv.OrgID, op.ID, "completed"); err != nil {
		log.Printf("advisor: could not close summary receipt %s", op.ID)
	}
}
