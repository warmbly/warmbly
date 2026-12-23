package twenty

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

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
	if out.Provider == models.CRMProviderNative && !out.Config.BelongsTo(provider) {
		out.Config = models.DefaultCRMProviderConfigFor(provider)
	}
	var target *models.TwentyTargetBinding
	if t, targetErr := s.d.Repo.GetTwentyTarget(ctx, orgID); targetErr == nil {
		target = t
		out.TwentyTarget = target
	}
	if out.ConnectionID != nil && s.d.Connections != nil {
		if conn, cerr := s.d.Connections.GetConnection(ctx, orgID, *out.ConnectionID); cerr == nil && conn != nil {
			acct := &models.CRMAccount{
				ExternalID: conn.ExternalAccountID,
				Name:       conn.ExternalAccountName,
				Status:     string(conn.Status),
				Health:     conn.Health,
			}
			if acct.Name == "" {
				acct.Name = conn.Label
			}
			if target != nil {
				if acct.ExternalID == "" {
					acct.ExternalID = target.WorkspaceID
				}
				if target.Origin != "" {
					acct.AppURL = strings.TrimRight(target.Origin, "/")
				}
			}
			out.Account = acct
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
	} else if !row.Config.BelongsTo(provider) {
		row.Config = models.DefaultCRMProviderConfigFor(provider)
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
		target, terr := s.d.Repo.GetTwentyTarget(ctx, orgID)
		if terr != nil {
			return nil, errx.InternalError()
		}
		if target == nil || target.ConnectionID == nil || *target.ConnectionID != *row.ConnectionID {
			return nil, errTargetUnavailable
		}
		if target.State == models.TwentyTargetBlocked {
			return nil, errTargetUnavailable
		}
		client, xerr := s.clientWithTarget(ctx, orgID, *row.ConnectionID, target)
		if xerr != nil {
			return nil, xerr
		}
		if !wasTwenty || target.State == models.TwentyTargetPending {
			if _, _, err := s.verifyTargetReadiness(ctx, client, target); err != nil {
				return nil, userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, err)
			}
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
			if run.State == models.TwentyCutoverStaging {
				if ok, merr := cutover.MarkReady(ctx, run); merr != nil || !ok {
					return nil, errx.InternalError()
				}
			}
			if _, xerr := cutover.Activate(ctx, orgID, run.ID, run.ReviewToken, row); xerr != nil {
				return nil, xerr
			}
		} else if err := s.d.Repo.UpsertSettings(ctx, row); err != nil {
			return nil, errx.InternalError()
		}
		s.Forget(orgID)
		s.EnsureWebhooks(ctx, orgID, *row.ConnectionID, client)
		if !wasTwenty && s.puller != nil {
			go s.initialPull(orgID)
		}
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

func (s *Service) initialPull(orgID uuid.UUID) {
	if s == nil || s.puller == nil {
		return
	}
	s.puller.PullOrgIsolated(context.Background(), orgID)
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

func (s *Service) verifyTargetReadiness(ctx context.Context, client *Client, target *models.TwentyTargetBinding) ([]MetadataObject, uuid.UUID, error) {
	if target == nil {
		return nil, uuid.Nil, errTargetUnavailable
	}
	expectedWS, parseErr := uuid.Parse(target.WorkspaceID)
	if parseErr != nil || expectedWS == uuid.Nil {
		return nil, uuid.Nil, errTargetUnavailable
	}
	objects, wsID, err := collectReadyMetadata(ctx, client, expectedWS)
	if err != nil {
		var pe *twentyrest.Error
		if errors.As(err, &pe) {
			return nil, uuid.Nil, err
		}
		return nil, uuid.Nil, errTargetUnavailable
	}
	if wsID != expectedWS {
		return nil, uuid.Nil, errTargetUnavailable
	}
	if _, err := client.ListWorkspaceMembers(ctx, 1, ""); err != nil {
		return nil, uuid.Nil, err
	}
	return objects, wsID, nil
}

func (s *Service) Metadata(ctx context.Context, orgID uuid.UUID) (*models.CRMMetadata, *errx.Error) {
	o, xerr := s.mustResolve(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	workspaceID, parseErr := uuid.Parse(o.Target.WorkspaceID)
	if parseErr != nil || workspaceID == uuid.Nil {
		return nil, errTargetUnavailable
	}
	var objects []MetadataObject
	after := ""
	completed := false
	for pageNo := 0; pageNo < 10; pageNo++ {
		page, err := o.Client.ListMetadata(ctx, 200, after)
		if err != nil {
			return nil, userErrorWithAuth(ctx, s.d.Connections, o.Target.ConnectionID, err)
		}
		for _, obj := range page.Data {
			if obj.WorkspaceID != uuid.Nil && obj.WorkspaceID != workspaceID {
				return nil, errTargetUnavailable
			}
			objects = append(objects, obj)
		}
		if !page.PageInfo.HasNextPage {
			completed = true
			break
		}
		if page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == after {
			return nil, errx.New(errx.Conflict, "Twenty returned an invalid metadata cursor")
		}
		after = page.PageInfo.EndCursor
	}
	if !completed {
		return nil, errx.New(errx.Conflict, "Twenty workspace has too many metadata objects to read safely")
	}
	out := &models.CRMMetadata{LifecycleStages: []models.CRMOption{}, LeadStatuses: []models.CRMOption{}, TaskTypes: []models.CRMOption{}, Properties: []models.CRMProperty{}, Pipelines: []models.CRMOption{}}
	if s.d.CRM != nil {
		if pipes, perr := s.d.CRM.ListPipelines(ctx, orgID); perr == nil {
			for _, p := range pipes {
				out.Pipelines = append(out.Pipelines, models.CRMOption{Value: p.ID.String(), Label: p.Name})
			}
		}
	}
	lifecycleField := strings.TrimSpace(o.Config.FieldMap["lifecycle_stage"])
	leadStatusField := strings.TrimSpace(o.Config.FieldMap["lead_status"])
	for _, object := range objects {
		if object.WorkspaceID != workspaceID {
			return nil, errTargetUnavailable
		}
		if !strings.EqualFold(object.NameSingular, kindPerson) {
			continue
		}
		for _, field := range object.Fields {
			if !field.IsActive || field.IsSystem && field.IsUIReadOnly {
				continue
			}
			out.Properties = append(out.Properties, models.CRMProperty{Name: field.Name, Label: field.LabelOrName(), Type: strings.ToLower(field.Type), GroupName: object.LabelSingular, ReadOnly: field.IsUIReadOnly})
			if len(field.Options) > 0 {
				if lifecycleField != "" && field.Name == lifecycleField {
					out.LifecycleStages = metadataFieldOptions(field.Options)
				}
				if leadStatusField != "" && field.Name == leadStatusField {
					out.LeadStatuses = metadataFieldOptions(field.Options)
				}
			}
		}
	}
	return out, nil
}

func metadataFieldOptions(opts []MetadataOption) []models.CRMOption {
	out := make([]models.CRMOption, 0, len(opts))
	for _, opt := range opts {
		if opt.IsActive != nil && !*opt.IsActive {
			continue
		}
		val := strings.TrimSpace(opt.Value)
		if val == "" {
			continue
		}
		lbl := strings.TrimSpace(opt.Label)
		if lbl == "" {
			lbl = val
		}
		out = append(out, models.CRMOption{Value: val, Label: lbl})
	}
	return out
}

func (s *Service) Owners(ctx context.Context, orgID uuid.UUID) ([]models.CRMOwner, *errx.Error) {
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	var owners []models.CRMOwner
	after := ""
	completed := false
	for i := 0; i < 20; i++ {
		page, err := client.ListWorkspaceMembers(ctx, 200, after)
		if err != nil {
			return nil, userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, err)
		}
		for _, member := range page.Data.WorkspaceMembers {
			owners = append(owners, models.CRMOwner{
				ExternalID: member.ID.String(),
				Email:      strings.ToLower(strings.TrimSpace(member.UserEmail)),
				FirstName:  strings.TrimSpace(member.Name.FirstName),
				LastName:   strings.TrimSpace(member.Name.LastName),
			})
		}
		if !page.PageInfo.HasNextPage {
			completed = true
			break
		}
		if page.PageInfo.EndCursor == "" || page.PageInfo.EndCursor == after {
			return nil, errx.New(errx.Conflict, "Twenty returned an invalid member cursor")
		}
		after = page.PageInfo.EndCursor
	}
	if !completed {
		return nil, errx.New(errx.Conflict, "Twenty workspace has too many members to sync safely")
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
	if _, _, xerr := s.selectedClient(ctx, orgID); xerr != nil {
		return nil, xerr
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
	_, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return xerr
	}
	if s.puller == nil {
		return errx.NewWithIdentifier(errx.Conflict, "crm_sync_scheduled", "Twenty sync runs automatically on the self-hosted consumer.")
	}
	key := "pull:" + orgID.String()
	if !s.claim(ctx, key, 4*time.Minute) {
		return errx.NewWithIdentifier(errx.TooManyRequests, "crm_sync_running", "A sync just started. It finishes in a minute or two.")
	}
	connID := *target.ConnectionID
	gen := target.Generation
	go func() {
		defer s.release(context.Background(), key)
		pctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
		defer cancel()
		if err := s.puller.PullOrganization(pctx, orgID); err != nil {
			if cur, terr := s.d.Repo.GetTwentyTarget(pctx, orgID); terr == nil && cur != nil && cur.ConnectionID != nil && *cur.ConnectionID == connID && cur.Generation == gen {
				markAuthError(pctx, s.d.Connections, connID, err)
			}
			log.Warn().Err(err).Str("org_id", orgID.String()).Msg("twenty: manual sync failed")
		}
	}()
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
