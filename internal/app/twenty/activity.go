package twenty

import (
	"context"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/models"
)

// LeadHolder pauses a contact's campaigns when CRM exit rules trigger.
type LeadHolder interface {
	HoldLeadEverywhere(ctx context.Context, contactID uuid.UUID, until *time.Time, reason, source string) ([]uuid.UUID, error)
}

// Realtime notifies the dashboard when mirrored CRM data changes.
type Realtime interface {
	PublishCRMSynced(ctx context.Context, orgID uuid.UUID, objects []string, contactID string)
}

// OnEvent receives Warmbly platform events (positive replies, contact edits)
// and queues Twenty CRM outbox jobs when Twenty is the active workspace CRM.
func (s *CRMMode) OnEvent(ctx context.Context, orgID uuid.UUID, eventType models.WebhookEventType, data any) {
	m, ok := data.(map[string]any)
	if !ok || orgID == uuid.Nil || !s.Active(ctx, orgID) {
		return
	}
	switch eventType {
	case models.WebhookEventCampaignReplyReceived:
		intent, _ := m["intent"].(string)
		if models.ReplyIntentType(intent) != models.ReplyIntentPositive {
			return
		}
		cidStr, _ := m["contact_id"].(string)
		if _, err := uuid.Parse(cidStr); err != nil {
			return
		}
		dedupe := "twenty:outcome:" + cidStr
		if mid, _ := m["_message_id"].(string); mid != "" {
			dedupe = "twenty:outcome:" + mid
		}
		if err := s.repo.EnqueueJob(ctx, &models.CRMSyncJob{
			OrganizationID: orgID,
			Provider:       models.CRMProviderTwenty,
			Kind:           models.CRMJobReplyOutcome,
			DedupeKey:      dedupe,
			Subject:        strVal(m, "contact_email"),
			Payload: map[string]any{
				"contact_id":       cidStr,
				"contact_email":    strVal(m, "contact_email"),
				"campaign_id":      strVal(m, "campaign_id"),
				"email_account_id": strVal(m, "email_account_id"),
			},
		}); err != nil {
			log.Warn().Err(err).Str("org_id", orgID.String()).Msg("twenty: could not queue reply outcome")
		}
	case models.WebhookEventContactUpdated:
		if strVal(m, "entity_type") != string(models.AuditEntityContact) {
			return
		}
		if md, ok := m["metadata"].(map[string]string); ok && md["crm"] != "" {
			return
		}
		id := strVal(m, "entity_id")
		if _, err := uuid.Parse(id); err != nil {
			return
		}
		_ = s.repo.EnqueueJob(ctx, &models.CRMSyncJob{
			OrganizationID: orgID,
			Provider:       models.CRMProviderTwenty,
			Kind:           models.CRMJobPushContact,
			DedupeKey:      "twenty:contact:" + id,
			Subject:        "Contact " + id[:8],
			Payload:        map[string]any{"contact_id": id},
			NextAttemptAt:  time.Now().Add(10 * time.Second),
		})
	}
}

func (d *Drainer) replyOutcome(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, p map[string]any) error {
	settings, err := d.Repo.GetSettings(ctx, orgID)
	if err != nil || settings == nil {
		return err
	}
	contactID, err := uuid.Parse(strVal(p, "contact_id"))
	if err != nil || contactID == uuid.Nil {
		return nil
	}
	cfg := settings.Config.PositiveReply
	if cfg.CreateDeal && cfg.DealPipelineID != nil && cfg.DealStageID != nil && d.CRM != nil {
		deals, err := d.CRM.GetDealsByContact(ctx, orgID, contactID)
		if err != nil {
			return err
		}
		for _, dl := range deals {
			if dl.Status == models.DealStatusOpen {
				if link, lerr := d.Repo.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, models.CRMObjectDeal, dl.ID); lerr == nil && link != nil && link.ExternalID != "" {
					return nil
				}
				// Retained unlinked open deal: resume its Twenty push before skipping.
				if ext := NewCRMExternal(d.Repo, d.Connections); ext != nil {
					if xerr := ext.PushDealCreate(ctx, orgID, &dl); xerr != nil {
						return xerr
					}
				}
				return nil
			}
		}
		name := strVal(p, "contact_email")
		if d.Contacts != nil {
			if rows, xerr := d.Contacts.GetByIDsAndOrganization(ctx, orgID, []uuid.UUID{contactID}); xerr == nil && len(rows) > 0 {
				c := rows[0]
				if n := strings.TrimSpace(firstNonEmpty(c.Company, strings.TrimSpace(c.FirstName+" "+c.LastName), c.Email)); n != "" {
					name = n
				}
			}
		}
		create := &models.CreateDeal{
			PipelineID: *cfg.DealPipelineID,
			StageID:    *cfg.DealStageID,
			ContactID:  &contactID,
			Name:       name,
		}
		if cid, err := uuid.Parse(strVal(p, "campaign_id")); err == nil {
			create.CampaignID = &cid
		}
		if acct, err := uuid.Parse(strVal(p, "email_account_id")); err == nil {
			create.SourceMailboxID = &acct
			if uid, _ := d.Repo.MailboxUser(ctx, orgID, acct); uid != nil {
				create.AssignedTo = uid
			}
		}
		deal, derr := d.CRM.CreateDeal(ctx, orgID, create)
		if derr != nil {
			return derr
		}
		ext := NewCRMExternal(d.Repo, d.Connections)
		if xerr := ext.PushDealCreate(ctx, orgID, deal); xerr != nil {
			if xerr.Identifier != "crm_sync_pending" {
				_ = d.CRM.DeleteDeal(ctx, orgID, deal.ID)
			}
			return xerr
		}
		if d.Realtime != nil {
			d.Realtime.PublishCRMSynced(ctx, orgID, []string{"deal", "contact"}, contactID.String())
		}
	}
	_ = target
	return nil
}

func strVal(m map[string]any, k string) string {
	v, _ := m[k].(string)
	return strings.TrimSpace(v)
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}
