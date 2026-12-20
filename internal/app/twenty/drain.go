package twenty

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/idlepoll"
	"github.com/warmbly/warmbly/internal/repository"
)

const (
	drainEvery    = 2 * time.Second
	drainIdleMax  = 10 * time.Second
	drainPerTick  = 25
	drainLease    = 3 * time.Minute
	maxRetries    = 6
	backfillBatch = 40
)

var drainRetryDelays = []time.Duration{time.Minute, 5 * time.Minute, 30 * time.Minute, 2 * time.Hour, 6 * time.Hour, 12 * time.Hour}

type errContinue struct{ payload map[string]any }

func (e *errContinue) Error() string { return "continue" }

// Drainer processes queued Twenty CRM sync jobs in the consumer process.
type Drainer struct {
	Repo        repository.CRMProviderRepository
	CRM         repository.CRMRepository
	Contacts    ContactReader
	Connections ConnectionReader
	Realtime    Realtime
}

// RunDrainer claims and executes Twenty CRM sync jobs until ctx is canceled.
func (d *Drainer) RunDrainer(ctx context.Context) {
	if d == nil || d.Repo == nil || d.Connections == nil {
		return
	}
	pace := idlepoll.Pace{Min: drainEvery, Max: drainIdleMax}
	t := time.NewTimer(drainEvery)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			ran := 0
			for ran < drainPerTick && ctx.Err() == nil {
				jobs, err := d.Repo.ClaimJobs(ctx, models.CRMProviderTwenty, 1, drainLease)
				if err != nil {
					log.Warn().Err(err).Msg("twenty: claim drain jobs")
					break
				}
				if len(jobs) == 0 {
					break
				}
				d.runJob(ctx, &jobs[0])
				ran++
			}
			t.Reset(pace.Next(ran, ran >= drainPerTick))
		}
	}
}

func (d *Drainer) runJob(ctx context.Context, job *models.CRMSyncJob) {
	jctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()

	settings, err := d.Repo.GetSettings(jctx, job.OrganizationID)
	if err != nil || settings == nil || settings.Provider != models.CRMProviderTwenty || settings.ConnectionID == nil {
		_ = d.Repo.FailJob(ctx, job, "Twenty is no longer this workspace's CRM", nil)
		return
	}
	target, err := d.Repo.GetTwentyTarget(jctx, job.OrganizationID)
	if err != nil || target == nil || target.State != models.TwentyTargetActive || target.ConnectionID == nil || *target.ConnectionID != *settings.ConnectionID {
		_ = d.Repo.FailJob(ctx, job, "Twenty target is not active", nil)
		return
	}

	err = d.execute(jctx, job, target)
	if err == nil {
		_ = d.Repo.CompleteJob(ctx, job)
		return
	}
	var cont *errContinue
	if errors.As(err, &cont) {
		_ = d.Repo.ContinueJob(ctx, job, cont.payload)
		return
	}
	if job.Attempts < maxRetries {
		at := time.Now().Add(drainRetryDelays[min(max(job.Attempts-1, 0), len(drainRetryDelays)-1)])
		_ = d.Repo.FailJob(ctx, job, "Twenty sync failed; retrying.", &at)
		return
	}
	_ = d.Repo.FailJob(ctx, job, "Twenty sync failed after retries.", nil)
}

func (d *Drainer) execute(ctx context.Context, job *models.CRMSyncJob, target *models.TwentyTargetBinding) error {
	switch job.Kind {
	case models.CRMJobReplyOutcome:
		return d.replyOutcome(ctx, job.OrganizationID, target, job.Payload)
	case models.CRMJobBackfill:
		return d.backfill(ctx, job.OrganizationID, job.Payload)
	case models.CRMJobRefreshObject:
		return d.refreshFromWebhook(ctx, job.OrganizationID, target, job.Payload)
	case models.CRMJobPushContact, "push_person":
		projection, err := ContactProjectionFromEvent(job.Payload)
		if err != nil && d.Contacts != nil {
			if cid, perr := uuid.Parse(strVal(job.Payload, "contact_id")); perr == nil && cid != uuid.Nil {
				if rows, xerr := d.Contacts.GetByIDsAndOrganization(ctx, job.OrganizationID, []uuid.UUID{cid}); xerr == nil && len(rows) > 0 {
					c := rows[0]
					projection = ContactProjection{LocalID: c.ID, PrimaryEmail: c.Email}
					if c.FirstName != "" {
						v := c.FirstName
						projection.FirstName = &v
					}
					if c.LastName != "" {
						v := c.LastName
						projection.LastName = &v
					}
					if c.Phone != "" {
						v := c.Phone
						projection.Phone = &v
					}
					err = nil
				}
			}
		}
		if err != nil {
			return err
		}
		pusher := PeoplePusher{Repo: d.Repo, Connections: d.Connections}
		_, err = pusher.PushContact(ctx, job.OrganizationID, *target.ConnectionID, projection)
		return err
	default:
		return nil
	}
}

func (d *Drainer) refreshFromWebhook(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, p map[string]any) error {
	extID, err := uuid.Parse(strVal(p, "external_id"))
	if err != nil || extID == uuid.Nil {
		return nil
	}
	cfg, conn, err := d.Connections.ConnectionConfig(ctx, orgID, *target.ConnectionID)
	if err != nil || conn == nil {
		return err
	}
	origin, _ := cfg["origin"].(string)
	apiKey, _ := cfg["api_key"].(string)
	client, err := NewClient(origin, apiKey)
	if err != nil {
		return err
	}
	objType := strVal(p, "object_type")
	switch objType {
	case "person":
		person, err := client.GetPerson(ctx, extID)
		if err != nil {
			return nil
		}
		set, err := BuildPeopleMirrorSet(ctx, d.Repo, orgID, []Person{person})
		if err != nil {
			return err
		}
		for _, rec := range set.Contacts {
			if err := d.Repo.UpsertContactRecord(ctx, rec); err != nil {
				return err
			}
		}
		if d.Realtime != nil {
			d.Realtime.PublishCRMSynced(ctx, orgID, []string{"contact"}, "")
		}
	case "opportunity", "task", "note":
		if d.Realtime != nil {
			d.Realtime.PublishCRMSynced(ctx, orgID, []string{objType}, "")
		}
	}
	return nil
}

var backfillKinds = []struct{ flag, object string }{
	{"deals", models.CRMObjectDeal},
	{"tasks", models.CRMObjectTask},
	{"notes", models.CRMObjectNote},
}

func (d *Drainer) backfill(ctx context.Context, orgID uuid.UUID, p map[string]any) error {
	if d.CRM == nil {
		return nil
	}
	ext := NewCRMExternal(d.Repo, d.Connections)
	for _, k := range backfillKinds {
		if on, _ := p[k.flag].(bool); !on {
			continue
		}
		if done, _ := p["done_"+k.flag].(bool); done {
			continue
		}
		after, _ := uuid.Parse(strVal(p, "after_"+k.flag))
		ids, err := d.Repo.UnlinkedNative(ctx, orgID, k.object, after, backfillBatch)
		if err != nil {
			return err
		}
		for _, id := range ids {
			switch k.object {
			case models.CRMObjectDeal:
				if deal, derr := d.CRM.GetDeal(ctx, orgID, id); derr == nil && deal != nil {
					_ = ext.PushDealCreate(ctx, orgID, deal)
				}
			case models.CRMObjectTask:
				if task, terr := d.CRM.GetCRMTask(ctx, orgID, id); terr == nil && task != nil {
					_ = ext.PushTaskCreate(ctx, orgID, task)
				}
			case models.CRMObjectNote:
				if note, nerr := d.CRM.GetNote(ctx, orgID, id); nerr == nil && note != nil {
					_ = ext.PushNoteCreate(ctx, orgID, note)
				}
			}
			p["after_"+k.flag] = id.String()
		}
		if len(ids) < backfillBatch {
			p["done_"+k.flag] = true
		}
		return &errContinue{payload: p}
	}
	if d.Realtime != nil {
		d.Realtime.PublishCRMSynced(ctx, orgID, []string{"deal", "task", "note"}, "")
	}
	return nil
}
