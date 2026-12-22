package twenty

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// CutoverService coordinates read-only staged previews, guarded publication,
// and offline switch-back for Twenty Phase 2 CRM adoption.
type CutoverService struct {
	Repo        repository.CRMProviderRepository
	Connections Connections
}

// Start creates a new read-only staging run for the verified Twenty target,
// capturing the incumbent CRM mode and freezing the upper query bound.
func (c *CutoverService) Start(ctx context.Context, scope models.TwentySyncScope) (*models.TwentyCutoverRun, *errx.Error) {
	if c == nil || c.Repo == nil || scope.OrganizationID == uuid.Nil || scope.ConnectionID == uuid.Nil || scope.Generation <= 0 {
		return nil, errx.New(errx.BadRequest, "incomplete Twenty cutover scope")
	}
	settings, err := c.Repo.GetSettings(ctx, scope.OrganizationID)
	if err != nil {
		return nil, errx.InternalError()
	}
	var currentUpdated *time.Time
	if settings != nil {
		u := settings.UpdatedAt
		currentUpdated = &u
	}
	if active, err := c.Repo.GetActiveTwentyCutoverRun(ctx, scope.OrganizationID); err == nil && active != nil {
		switch active.State {
		case models.TwentyCutoverPublishing:
			if settings != nil && settings.Provider == provider && settings.ConnectionID != nil && *settings.ConnectionID == active.ConnectionID {
				return active, nil
			}
			_, _ = c.Repo.UpdateTwentyCutoverRunState(ctx, scope.OrganizationID, active.ID,
				active.State, models.TwentyCutoverCancelled, active.Counts, "interrupted publishing run superseded")
		case models.TwentyCutoverStaging, models.TwentyCutoverReadyForReview:
			if active.ConnectionID != scope.ConnectionID ||
				active.Generation != scope.Generation ||
				!sameSettingsTimestamp(currentUpdated, active.StartingSettingsUpdated) {
				_, _ = c.Repo.UpdateTwentyCutoverRunState(ctx, scope.OrganizationID, active.ID,
					active.State, models.TwentyCutoverCancelled, active.Counts, "superseded by newer cutover start")
			} else {
				return active, nil
			}
		default:
			return active, nil
		}
	}
	startingProvider := models.CRMProviderNative
	var startingConn *uuid.UUID
	var startingUpdated *time.Time
	if settings != nil {
		startingProvider = settings.Provider
		startingConn = settings.ConnectionID
		u := settings.UpdatedAt
		startingUpdated = &u
	}
	now := time.Now().UTC()
	rev := scope.ConfigurationRevision
	if rev <= 0 {
		rev = 1
	}
	run := &models.TwentyCutoverRun{
		ID:                      uuid.New(),
		OrganizationID:          scope.OrganizationID,
		ConnectionID:            scope.ConnectionID,
		Generation:              scope.Generation,
		ConfigurationRevision:   rev,
		StartingProvider:        startingProvider,
		StartingConnectionID:    startingConn,
		StartingSettingsUpdated: startingUpdated,
		State:                   models.TwentyCutoverStaging,
		ReviewToken:             uuid.New(),
		WindowUpper:             &now,
		Counts:                  map[string]int64{},
	}
	if err := c.Repo.CreateTwentyCutoverRun(ctx, run); err != nil {
		return nil, errx.InternalError()
	}
	return run, nil
}

// StagePeoplePage stages one read-only People page without modifying either authority.
func (c *CutoverService) StagePeoplePage(ctx context.Context, run *models.TwentyCutoverRun, people []Person) error {
	if run == nil || c == nil || c.Repo == nil {
		return errors.New("cutover run is required")
	}
	emails := make([]string, 0, len(people))
	for _, p := range people {
		if e := NormalizeEmail(p.Emails.PrimaryEmail); e != "" {
			emails = append(emails, e)
		}
	}
	localIDs, err := c.Repo.ContactIDsByEmail(ctx, run.OrganizationID, emails)
	if err != nil {
		return err
	}
	for _, p := range people {
		if p.ID == uuid.Nil {
			continue
		}
		outcome := models.TwentyStageUnlinkedPerson
		var candidate *uuid.UUID
		if email := NormalizeEmail(p.Emails.PrimaryEmail); email != "" {
			if id, ok := localIDs[email]; ok && id != uuid.Nil {
				outcome = models.TwentyStageMatch
				cid := id
				candidate = &cid
			}
		}
		projRaw, _ := json.Marshal(personProperties(p))
		if err := c.Repo.UpsertTwentyStageRow(ctx, &models.TwentyCutoverStageRow{
			OrganizationID:    run.OrganizationID,
			RunID:             run.ID,
			ObjectKind:        kindPerson,
			ProviderID:        p.ID,
			ProviderUpdatedAt: p.UpdatedAt,
			VersionDigest:     VersionDigest(p),
			CandidateLocalID:  candidate,
			Projection:        projRaw,
			Outcome:           outcome,
		}); err != nil {
			return err
		}
		if run.Counts == nil {
			run.Counts = map[string]int64{}
		}
		run.Counts[string(outcome)]++
	}
	return nil
}

// MarkReady transitions a staging run to ready_for_review once all pages are staged.
func (c *CutoverService) MarkReady(ctx context.Context, run *models.TwentyCutoverRun) (bool, error) {
	if run == nil || c == nil || c.Repo == nil {
		return false, errors.New("cutover run is required")
	}
	ok, err := c.Repo.UpdateTwentyCutoverRunState(ctx, run.OrganizationID, run.ID, models.TwentyCutoverStaging, models.TwentyCutoverReadyForReview, run.Counts, "")
	if ok {
		run.State = models.TwentyCutoverReadyForReview
	}
	return ok, err
}

// Activate commits the prepared run after verifying the review token and
// checking that incumbent settings have not drifted. If desired is non-nil, its
// config and setup-completion timestamp are persisted atomically in the same
// cutover transaction.
func (c *CutoverService) Activate(ctx context.Context, orgID, runID, reviewToken uuid.UUID, desired ...*repository.CRMSettingsRow) (*models.CRMSettings, *errx.Error) {
	if c == nil || c.Repo == nil || orgID == uuid.Nil || runID == uuid.Nil || reviewToken == uuid.Nil {
		return nil, errx.New(errx.BadRequest, "cutover activation parameters are required")
	}
	if !selectionEnabled() {
		return nil, errx.NewWithIdentifier(errx.Conflict, "twenty_rollout_gated",
			"Twenty CRM mode is disabled during rolling deployment; try again once all instances are updated.")
	}
	run, err := c.Repo.GetTwentyCutoverRun(ctx, orgID, runID)
	if err != nil {
		return nil, errx.InternalError()
	}
	if run == nil || run.ReviewToken != reviewToken || run.State != models.TwentyCutoverReadyForReview {
		return nil, errx.New(errx.Conflict, "Twenty cutover review is stale or invalid")
	}
	current, err := c.Repo.GetSettings(ctx, orgID)
	if err != nil {
		return nil, errx.InternalError()
	}
	if current != nil && current.Provider != run.StartingProvider {
		return nil, errx.New(errx.Conflict, "CRM settings changed during Twenty cutover review")
	}
	if run.StartingSettingsUpdated != nil && current != nil && !current.UpdatedAt.Equal(*run.StartingSettingsUpdated) {
		return nil, errx.New(errx.Conflict, "CRM settings changed during Twenty cutover review")
	}
	if run.StartingSettingsUpdated == nil && current != nil {
		return nil, errx.New(errx.Conflict, "CRM settings changed during Twenty cutover review")
	}
	target, err := c.Repo.GetTwentyTarget(ctx, orgID)
	if err != nil {
		return nil, errx.InternalError()
	}
	if target == nil || target.WorkspaceID == "" || target.Origin == "" {
		return nil, errTargetUnavailable
	}
	row := current
	if len(desired) > 0 && desired[0] != nil {
		row = desired[0]
	} else if row == nil {
		row = &repository.CRMSettingsRow{OrganizationID: orgID, Config: models.DefaultCRMProviderConfigFor(provider)}
	}
	connID := run.ConnectionID
	row.OrganizationID = orgID
	row.Provider = provider
	row.ConnectionID = &connID
	if _, err := c.Repo.ActivateTwentyCutoverTx(ctx, orgID, runID, connID, target.WorkspaceID, target.Origin, run.StartingSettingsUpdated, row); err != nil {
		return nil, errx.New(errx.Conflict, "Twenty cutover activation could not be completed")
	}
	return &models.CRMSettings{
		OrganizationID:   orgID,
		Provider:         row.Provider,
		ConnectionID:     row.ConnectionID,
		Config:           row.Config,
		SetupCompletedAt: row.SetupCompletedAt,
		UpdatedAt:        row.UpdatedAt,
	}, nil
}
