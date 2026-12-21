package twenty

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/twentyrest"
	"github.com/warmbly/warmbly/internal/repository"
)

// Settings returns the workspace's CRM mode with the connected account.
func (s *Service) Settings(ctx context.Context, orgID uuid.UUID) (*models.CRMSettings, *errx.Error) {
	row, err := s.d.Repo.GetSettings(ctx, orgID)
	if err != nil {
		return nil, errx.InternalError()
	}
	out := &models.CRMSettings{OrganizationID: orgID, Provider: models.CRMProviderNative, Config: models.DefaultCRMProviderConfigFor(provider)}
	if row == nil {
		return out, nil
	}
	out.Provider, out.ConnectionID, out.Config, out.SetupCompletedAt, out.UpdatedAt = row.Provider, row.ConnectionID, row.Config, row.SetupCompletedAt, row.UpdatedAt
	if target, targetErr := s.d.Repo.GetTwentyTarget(ctx, orgID); targetErr == nil {
		out.TwentyTarget = target
	}
	if out.ConnectionID != nil && s.d.Connections != nil {
		if conn, cerr := s.d.Connections.GetConnection(ctx, orgID, *out.ConnectionID); cerr == nil && conn != nil {
			out.Account = &models.CRMAccount{ExternalID: conn.ExternalAccountID, Name: conn.ExternalAccountName, Status: string(conn.Status), Health: conn.Health}
		}
	}
	return out, nil
}

// UpdateSettings switches the workspace's CRM and stores its choices.
func (s *Service) UpdateSettings(ctx context.Context, orgID uuid.UUID, upd *models.UpdateCRMSettings) (*models.CRMSettings, *errx.Error) {
	if upd == nil {
		return nil, errx.New(errx.BadRequest, "settings are required")
	}
	row, err := s.d.Repo.GetSettings(ctx, orgID)
	if err != nil {
		return nil, errx.InternalError()
	}
	var baselineUpdated *time.Time
	if row != nil {
		u := row.UpdatedAt
		baselineUpdated = &u
	}
	wasTwenty := row != nil && row.Provider == provider
	if row == nil {
		row = &repository.CRMSettingsRow{OrganizationID: orgID, Provider: models.CRMProviderNative, Config: models.DefaultCRMProviderConfigFor(provider)}
	}
	if upd.Config != nil {
		if err := upd.Config.Validate(); err != nil {
			return nil, errx.New(errx.BadRequest, err.Error())
		}
		row.Config = *upd.Config
		row.Config.For = provider
	}
	if upd.Provider != nil {
		switch *upd.Provider {
		case models.CRMProviderNative:
			row.Provider = models.CRMProviderNative
			row.ConnectionID = nil
		case provider:
			row.Provider = provider
			if upd.ConnectionID != nil {
				row.ConnectionID = upd.ConnectionID
			}
		default:
			return nil, errx.New(errx.BadRequest, "provider must be native or twenty")
		}
	} else if upd.ConnectionID != nil {
		row.ConnectionID = upd.ConnectionID
	}
	if upd.CompleteSetup {
		now := time.Now().UTC()
		row.SetupCompletedAt = &now
	}
	if row.Provider == provider {
		if row.ConnectionID == nil || s.d.Connections == nil {
			return nil, errx.New(errx.BadRequest, "connection_id is required to use Twenty as the CRM")
		}
		conn, cerr := s.d.Connections.GetConnection(ctx, orgID, *row.ConnectionID)
		if cerr != nil || conn == nil || conn.Provider != models.IntegrationTwenty ||
			(conn.Status != models.IntegrationStatusConnected && conn.Status != models.IntegrationStatusDegraded) {
			return nil, errx.New(errx.BadRequest, "connection_id must name a usable Twenty connection")
		}
		client, xerr := s.client(ctx, orgID, *row.ConnectionID)
		if xerr != nil {
			return nil, xerr
		}
		target, terr := s.d.Repo.GetTwentyTarget(ctx, orgID)
		if terr != nil {
			return nil, errx.InternalError()
		}
		if target == nil || target.ConnectionID == nil || *target.ConnectionID != *row.ConnectionID {
			return nil, errTwentyTargetUnavailable
		}
		if target.State == models.TwentyTargetBlocked {
			return nil, errTwentyTargetUnavailable
		}
		if !wasTwenty || target.State == models.TwentyTargetPending {
			// Route initial activation through CutoverService.Activate so authority
			// transitions and requested settings are committed atomically.
			cutover := &CutoverService{Repo: s.d.Repo, Connections: s.d.Connections}
			run, xerr := cutover.Start(ctx, models.TwentySyncScope{
				OrganizationID:        orgID,
				ConnectionID:          *row.ConnectionID,
				Generation:            target.Generation,
				ConfigurationRevision: target.ConfigurationRevision,
			})
			if xerr != nil {
				return nil, xerr
			}
			if !sameSettingsTimestamp(baselineUpdated, run.StartingSettingsUpdated) {
				return nil, errx.New(errx.Conflict, "CRM settings changed concurrently; please retry")
			}
			if ok, merr := cutover.MarkReady(ctx, run); merr != nil || !ok {
				return nil, errx.InternalError()
			}
			if _, xerr := cutover.Activate(ctx, orgID, run.ID, run.ReviewToken, row); xerr != nil {
				return nil, xerr
			}
		} else if err := s.d.Repo.UpsertSettings(ctx, row); err != nil {
			return nil, errx.InternalError()
		}
		s.Forget(orgID)
		s.EnsureWebhooks(ctx, orgID, *row.ConnectionID, client)
	} else {
		target, terr := s.d.Repo.GetTwentyTarget(ctx, orgID)
		if terr != nil {
			return nil, errx.InternalError()
		}
		var gen int64
		if target != nil {
			gen = target.Generation
		}
		if err := s.d.Repo.SwitchTwentyToNativeTx(ctx, orgID, gen, row); err != nil {
			return nil, errx.InternalError()
		}
		s.Forget(orgID)
	}
	return s.Settings(ctx, orgID)
}

func sameSettingsTimestamp(a, b *time.Time) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return a.Equal(*b)
}

func (s *Service) Metadata(ctx context.Context, orgID uuid.UUID) (*models.CRMMetadata, *errx.Error) {
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	page, err := client.ListMetadata(ctx, 200, "")
	if err != nil {
		if target != nil && target.ConnectionID != nil {
			markTwentyAuthError(ctx, s.d.Connections, *target.ConnectionID, err)
		}
		return nil, userError(err)
	}
	workspaceID, parseErr := uuid.Parse(target.WorkspaceID)
	if parseErr != nil || workspaceID == uuid.Nil {
		return nil, errTwentyTargetUnavailable
	}
	out := &models.CRMMetadata{LifecycleStages: []models.CRMOption{}, LeadStatuses: []models.CRMOption{}, TaskTypes: []models.CRMOption{}, Properties: []models.CRMProperty{}, Pipelines: []models.CRMOption{}}
	for _, object := range page.Data {
		if object.WorkspaceID != workspaceID {
			return nil, errTwentyTargetUnavailable
		}
		for _, field := range object.Fields {
			if !field.IsActive || field.IsSystem && field.IsUIReadOnly {
				continue
			}
			out.Properties = append(out.Properties, models.CRMProperty{Name: field.Name, Label: field.LabelOrName(), Type: strings.ToLower(field.Type), GroupName: object.LabelSingular, ReadOnly: field.IsUIReadOnly})
		}
	}
	return out, nil
}

func (s *Service) Owners(ctx context.Context, orgID uuid.UUID) ([]models.CRMOwner, *errx.Error) {
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	var owners []models.CRMOwner
	after := ""
	for i := 0; i < 20; i++ {
		page, err := client.ListWorkspaceMembers(ctx, 200, after)
		if err != nil {
			if target != nil && target.ConnectionID != nil {
				markTwentyAuthError(ctx, s.d.Connections, *target.ConnectionID, err)
			}
			return nil, userError(err)
		}
		for _, member := range page.Data.WorkspaceMembers {
			owners = append(owners, models.CRMOwner{ExternalID: member.ID.String(), Email: strings.ToLower(strings.TrimSpace(member.UserEmail))})
		}
		if !page.PageInfo.HasNextPage {
			break
		}
		if page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == after {
			return nil, errx.New(errx.Conflict, "Twenty returned an invalid member cursor")
		}
		after = page.PageInfo.EndCursor
	}
	if err := s.d.Repo.ReplaceOwners(ctx, orgID, provider, owners); err != nil {
		return nil, errx.InternalError()
	}
	out, err := s.d.Repo.ListOwners(ctx, orgID, provider)
	if err != nil {
		return nil, errx.InternalError()
	}
	return out, nil
}

func (s *Service) MapOwner(ctx context.Context, orgID uuid.UUID, externalID string, userID *uuid.UUID) *errx.Error {
	if err := s.d.Repo.SetOwnerUser(ctx, orgID, provider, externalID, userID); err != nil {
		if errors.Is(err, repository.ErrCRMRecordNotFound) {
			return errx.New(errx.NotFound, "owner or member not found")
		}
		return errx.InternalError()
	}
	return nil
}

func (s *Service) SyncHealth(ctx context.Context, orgID uuid.UUID) (*models.CRMSyncHealth, *errx.Error) {
	if !s.Active(ctx, orgID) {
		return nil, errTwentyTargetUnavailable
	}
	health, err := s.d.Repo.SyncHealth(ctx, orgID, provider)
	if err != nil {
		return nil, errx.InternalError()
	}
	return health, nil
}

func (s *Service) RetryFailed(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) (int64, *errx.Error) {
	n, err := s.d.Repo.RetryFailedJobs(ctx, orgID, provider, ids)
	if err != nil {
		return 0, errx.InternalError()
	}
	return n, nil
}

func (s *Service) DiscardFailed(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) (int64, *errx.Error) {
	n, err := s.d.Repo.DiscardFailedJobs(ctx, orgID, provider, ids)
	if err != nil {
		return 0, errx.InternalError()
	}
	return n, nil
}

func (s *Service) SyncNow(ctx context.Context, orgID uuid.UUID) *errx.Error {
	if !s.Active(ctx, orgID) {
		return errTwentyTargetUnavailable
	}
	if s.puller == nil {
		return errx.NewWithIdentifier(errx.Conflict, "crm_sync_scheduled", "Twenty sync runs automatically on the self-hosted consumer.")
	}
	if err := s.puller.PullOrganization(ctx, orgID); err != nil {
		return userError(err)
	}
	return nil
}

func userError(err error) *errx.Error {
	if err == nil {
		return nil
	}
	var xe *errx.Error
	if errors.As(err, &xe) {
		return xe
	}
	var pe *twentyrest.Error
	if errors.As(err, &pe) {
		switch pe.Category {
		case twentyrest.CategoryUnauthorized, twentyrest.CategoryForbidden:
			return errx.NewWithIdentifier(errx.Conflict, "crm_reauth_required", "Reconnect Twenty: the API key was revoked or lacks permission.")
		case twentyrest.CategoryNotFound:
			return errx.NewWithIdentifier(errx.NotFound, "crm_record_missing", "This record no longer exists in Twenty.")
		case twentyrest.CategoryValidation, twentyrest.CategoryInvalid:
			return errx.NewWithIdentifier(errx.Unprocessable, "crm_provider_rejected", "Twenty refused the change.")
		case twentyrest.CategoryRateLimited, twentyrest.CategoryUnavailable:
			return errx.NewWithIdentifier(errx.ServiceUnavailable, "crm_unavailable", "Twenty did not answer. Try again in a moment.")
		}
	}
	return errx.NewWithIdentifier(errx.Conflict, "crm_provider_unavailable", "Twenty could not complete that request. Check the connection and try again.")
}
