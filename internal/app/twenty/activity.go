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
func (s *Service) OnEvent(ctx context.Context, orgID uuid.UUID, eventType models.WebhookEventType, data any) {
	m, ok := data.(map[string]any)
	if !ok || orgID == uuid.Nil {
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
		if !s.authoritativeProviderSelected(ctx, orgID) {
			return
		}
		dedupe := "twenty:outcome:" + cidStr
		if mid, _ := m["_message_id"].(string); mid != "" {
			dedupe = "twenty:outcome:" + mid
		}
		if err := s.d.Repo.EnqueueJob(ctx, &models.CRMSyncJob{
			OrganizationID: orgID,
			Provider:       provider,
			Kind:           models.CRMJobReplyOutcome,
			DedupeKey:      dedupe,
			Subject:        str(m, "contact_email"),
			Payload: map[string]any{
				"contact_id":       cidStr,
				"contact_email":    str(m, "contact_email"),
				"campaign_id":      str(m, "campaign_id"),
				"email_account_id": str(m, "email_account_id"),
			},
		}); err != nil {
			log.Warn().Err(err).Str("org_id", orgID.String()).Msg("twenty: could not queue reply outcome")
		}
	case models.WebhookEventContactUpdated:
		if str(m, "entity_type") != string(models.AuditEntityContact) {
			return
		}
		if md, ok := m["metadata"].(map[string]string); ok && md["crm"] != "" {
			return
		}
		id := str(m, "entity_id")
		if _, err := uuid.Parse(id); err != nil {
			return
		}
		if !s.authoritativeProviderSelected(ctx, orgID) {
			return
		}
		_ = s.d.Repo.EnqueueJob(ctx, &models.CRMSyncJob{
			OrganizationID: orgID,
			Provider:       provider,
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
	contactID, err := uuid.Parse(str(p, "contact_id"))
	if err != nil || contactID == uuid.Nil {
		return nil
	}
	cfg := settings.Config.PositiveReply
	if (cfg.LifecycleStage != "" || cfg.LeadStatus != "") && target != nil && target.ConnectionID != nil {
		rec, rerr := d.Repo.GetContactRecord(ctx, orgID, contactID, provider)
		if rerr != nil {
			return rerr
		}
		if rec != nil && rec.ExternalID != "" {
			if extID, perr := uuid.Parse(rec.ExternalID); perr == nil && extID != uuid.Nil {
				patch := PersonUpdate{CustomFields: map[string]any{}}
				if cfg.LifecycleStage != "" {
					if prop := strings.TrimSpace(settings.Config.FieldMap["lifecycle_stage"]); prop != "" {
						patch.CustomFields[prop] = cfg.LifecycleStage
						rec.LifecycleStage = cfg.LifecycleStage
					}
				}
				if cfg.LeadStatus != "" {
					if prop := strings.TrimSpace(settings.Config.FieldMap["lead_status"]); prop != "" {
						patch.CustomFields[prop] = cfg.LeadStatus
						rec.LeadStatus = cfg.LeadStatus
					}
				}
				if len(patch.CustomFields) > 0 {
					var client *Client
					if d.ClientFactory != nil {
						client, err = d.ClientFactory(ctx, orgID, *target.ConnectionID)
					} else if d.Connections != nil {
						cfgMap, conn, cerr := d.Connections.ConnectionConfig(ctx, orgID, *target.ConnectionID)
						if cerr != nil || conn == nil {
							return cerr
						}
						origin, _ := cfgMap["origin"].(string)
						apiKey, _ := cfgMap["api_key"].(string)
						client, err = NewClientForWorkspace(origin, apiKey, workspaceBudgetKey(target, *target.ConnectionID), d.Cache)
					}
					if err != nil {
						return err
					}
					if client != nil {
						person, uerr := client.UpdatePerson(ctx, extID, patch)
						if uerr != nil {
							markAuthError(ctx, d.Connections, *target.ConnectionID, uerr)
							return uerr
						}
						applyMappedPersonFields(rec, settings, person)
						rec.SyncedAt = time.Now().UTC()
						_ = d.Repo.UpsertContactRecord(ctx, rec)
						if d.Realtime != nil {
							d.Realtime.PublishCRMSynced(ctx, orgID, []string{"contact"}, contactID.String())
						}
					}
				}
			}
		}
	}
	if cfg.CreateDeal && cfg.DealPipelineID != nil && cfg.DealStageID != nil && d.CRM != nil {
		deals, err := d.CRM.GetDealsByContact(ctx, orgID, contactID)
		if err != nil {
			return err
		}
		for _, dl := range deals {
			if dl.Status == models.DealStatusOpen {
				if link, lerr := d.Repo.GetLinkByLocal(ctx, orgID, provider, models.CRMObjectDeal, dl.ID); lerr == nil && link != nil && link.ExternalID != "" {
					return nil
				}
				// Retained unlinked open deal: resume its Twenty push before skipping.
				if ext := d.external(); ext != nil {
					if xerr := ext.PushDealCreate(ctx, orgID, &dl); xerr != nil {
						return xerr
					}
				}
				return nil
			}
		}
		name := str(p, "contact_email")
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
		if cid, err := uuid.Parse(str(p, "campaign_id")); err == nil {
			create.CampaignID = &cid
		}
		if acct, err := uuid.Parse(str(p, "email_account_id")); err == nil {
			create.SourceMailboxID = &acct
			if uid, _ := d.Repo.MailboxUser(ctx, orgID, acct); uid != nil {
				create.AssignedTo = uid
			}
		}
		deal, derr := d.CRM.CreateDeal(ctx, orgID, create)
		if derr != nil {
			return derr
		}
		ext := d.external()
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

func str(m map[string]any, k string) string {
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
