package twenty

import (
	"context"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

var errTwentyCRMDisabled = errx.NewWithIdentifier(errx.NotImplemented, "twenty_crm_disabled", "This Twenty operation is not available yet.")

var errTwentyTargetUnavailable = errx.NewWithIdentifier(errx.Conflict, "twenty_target_unavailable", "Verify the connected Twenty workspace before selecting it as your CRM.")

// Importer creates a Warmbly contact import draft from a CSV reader.
type Importer interface {
	Create(ctx context.Context, orgID, userID uuid.UUID, r io.Reader, filename string) (*models.ContactImport, *errx.Error)
}

// Suppressor checks workspace suppression state before importing.
type Suppressor interface {
	IsRecipientSuppressed(ctx context.Context, orgID uuid.UUID, email string) (*models.SuppressedRecipient, error)
}

// ContactReader reads local Warmbly contacts for ContactView and LinkContact.
type ContactReader interface {
	GetByIDsAndOrganization(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) ([]models.Contact, *errx.Error)
}

// CRMMode is the Twenty CRM provider adapter. Reads are performed against the
// verified organization-owned connection; unsupported writes never fall back to
// Warmbly's native CRM.
type CRMMode struct {
	repo  repository.CRMProviderRepository
	conns interface {
		GetConnection(context.Context, uuid.UUID, uuid.UUID) (*models.IntegrationConnection, error)
		ConnectionConfig(context.Context, uuid.UUID, uuid.UUID) (map[string]any, *models.IntegrationConnection, error)
	}
	contacts      ContactReader
	importer      Importer
	suppress      Suppressor
	publicURL     string
	webhookSecret string
	pull          func(context.Context, uuid.UUID) error
}

func NewCRMMode(repo repository.CRMProviderRepository, conns interface {
	GetConnection(context.Context, uuid.UUID, uuid.UUID) (*models.IntegrationConnection, error)
	ConnectionConfig(context.Context, uuid.UUID, uuid.UUID) (map[string]any, *models.IntegrationConnection, error)
}) *CRMMode {
	return &CRMMode{repo: repo, conns: conns}
}

// SetPuller connects the mode to the process-local pull scheduler. It is
// optional because the backend can still serve reads while a consumer owns the
// scheduled pull loop.
func (s *CRMMode) SetPuller(pull func(context.Context, uuid.UUID) error) { s.pull = pull }

// SetWebhookConfig sets the backend public HTTPS origin and signing secret used
// for automatic Twenty workspace webhook registration and HMAC verification.
func (s *CRMMode) SetWebhookConfig(publicURL, secret string) {
	s.publicURL = strings.TrimSpace(publicURL)
	s.webhookSecret = strings.TrimSpace(secret)
}

// SetImportDeps wires optional contact, importer, and suppression collaborators.
func (s *CRMMode) SetImportDeps(contacts ContactReader, importer Importer, suppress Suppressor) {
	s.contacts = contacts
	s.importer = importer
	s.suppress = suppress
}

func (s *CRMMode) Name() models.CRMProvider                { return models.CRMProviderTwenty }
func (s *CRMMode) Integration() models.IntegrationProvider { return models.IntegrationTwenty }
func (s *CRMMode) Forget(uuid.UUID)                        {}

func (s *CRMMode) Active(ctx context.Context, orgID uuid.UUID) bool {
	row, err := s.repo.GetSettings(ctx, orgID)
	if err != nil || row == nil || row.Provider != models.CRMProviderTwenty || row.ConnectionID == nil {
		return false
	}
	target, err := s.repo.GetTwentyTarget(ctx, orgID)
	return err == nil && target != nil && target.State == models.TwentyTargetActive && target.ConnectionID != nil && *target.ConnectionID == *row.ConnectionID
}

func (s *CRMMode) Settings(ctx context.Context, orgID uuid.UUID) (*models.CRMSettings, *errx.Error) {
	row, err := s.repo.GetSettings(ctx, orgID)
	if err != nil {
		return nil, errx.InternalError()
	}
	out := &models.CRMSettings{OrganizationID: orgID, Provider: models.CRMProviderNative, Config: models.DefaultCRMProviderConfigFor(models.CRMProviderTwenty)}
	if row == nil {
		return out, nil
	}
	out.Provider, out.ConnectionID, out.Config, out.SetupCompletedAt, out.UpdatedAt = row.Provider, row.ConnectionID, row.Config, row.SetupCompletedAt, row.UpdatedAt
	if target, targetErr := s.repo.GetTwentyTarget(ctx, orgID); targetErr == nil {
		out.TwentyTarget = target
	}
	if out.ConnectionID != nil && s.conns != nil {
		if conn, cerr := s.conns.GetConnection(ctx, orgID, *out.ConnectionID); cerr == nil && conn != nil {
			out.Account = &models.CRMAccount{ExternalID: conn.ExternalAccountID, Name: conn.ExternalAccountName, Status: string(conn.Status), Health: conn.Health}
		}
	}
	return out, nil
}

func (s *CRMMode) UpdateSettings(ctx context.Context, orgID uuid.UUID, upd *models.UpdateCRMSettings) (*models.CRMSettings, *errx.Error) {
	if upd == nil {
		return nil, errx.New(errx.BadRequest, "settings are required")
	}
	row, err := s.repo.GetSettings(ctx, orgID)
	if err != nil {
		return nil, errx.InternalError()
	}
	wasTwenty := row != nil && row.Provider == models.CRMProviderTwenty
	if row == nil {
		row = &repository.CRMSettingsRow{OrganizationID: orgID, Provider: models.CRMProviderNative, Config: models.DefaultCRMProviderConfigFor(models.CRMProviderTwenty)}
	}
	if upd.Config != nil {
		if err := upd.Config.Validate(); err != nil {
			return nil, errx.New(errx.BadRequest, err.Error())
		}
		row.Config = *upd.Config
		row.Config.For = models.CRMProviderTwenty
	}
	if upd.Provider != nil {
		switch *upd.Provider {
		case models.CRMProviderNative:
			row.Provider = models.CRMProviderNative
			row.ConnectionID = nil
		case models.CRMProviderTwenty:
			row.Provider = models.CRMProviderTwenty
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
	if row.Provider == models.CRMProviderTwenty {
		if row.ConnectionID == nil || s.conns == nil {
			return nil, errx.New(errx.BadRequest, "connection_id is required to use Twenty as the CRM")
		}
		conn, cerr := s.conns.GetConnection(ctx, orgID, *row.ConnectionID)
		if cerr != nil || conn == nil || conn.Provider != models.IntegrationTwenty ||
			(conn.Status != models.IntegrationStatusConnected && conn.Status != models.IntegrationStatusDegraded) {
			return nil, errx.New(errx.BadRequest, "connection_id must name a usable Twenty connection")
		}
		client, xerr := s.client(ctx, orgID, *row.ConnectionID)
		if xerr != nil {
			return nil, xerr
		}
		target, terr := s.repo.GetTwentyTarget(ctx, orgID)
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
			// transitions are staged, reviewed, and committed atomically.
			cutover := &CutoverService{Repo: s.repo}
			run, xerr := cutover.Start(ctx, models.TwentySyncScope{
				OrganizationID:        orgID,
				ConnectionID:          *row.ConnectionID,
				Generation:            target.Generation,
				ConfigurationRevision: target.ConfigurationRevision,
			})
			if xerr != nil {
				return nil, xerr
			}
			if ok, merr := cutover.MarkReady(ctx, run); merr != nil || !ok {
				return nil, errx.InternalError()
			}
			if _, xerr := cutover.Activate(ctx, orgID, run.ID, run.ReviewToken); xerr != nil {
				return nil, xerr
			}
		}
		if err := s.repo.UpsertSettings(ctx, row); err != nil {
			return nil, errx.InternalError()
		}
		s.EnsureWebhooks(ctx, orgID, *row.ConnectionID, client)
	} else {
		target, terr := s.repo.GetTwentyTarget(ctx, orgID)
		if terr != nil {
			return nil, errx.InternalError()
		}
		var gen int64
		if target != nil {
			gen = target.Generation
		}
		if err := s.repo.SwitchTwentyToNativeTx(ctx, orgID, gen, row); err != nil {
			return nil, errx.InternalError()
		}
	}
	return s.Settings(ctx, orgID)
}

func (s *CRMMode) client(ctx context.Context, orgID, connectionID uuid.UUID) (*Client, *errx.Error) {
	if s.conns == nil || connectionID == uuid.Nil {
		return nil, errTwentyTargetUnavailable
	}
	config, conn, err := s.conns.ConnectionConfig(ctx, orgID, connectionID)
	if err != nil || conn == nil || conn.OrganizationID != orgID || conn.Provider != models.IntegrationTwenty {
		return nil, errTwentyTargetUnavailable
	}
	origin, _ := config["origin"].(string)
	apiKey, _ := config["api_key"].(string)
	client, err := NewClient(origin, apiKey)
	if err != nil {
		return nil, errx.NewPublic(errx.BadRequest, "The Twenty connection details are invalid.")
	}
	return client, nil
}

func (s *CRMMode) selectedClient(ctx context.Context, orgID uuid.UUID) (*Client, *models.TwentyTargetBinding, *errx.Error) {
	row, err := s.repo.GetSettings(ctx, orgID)
	if err != nil || row == nil || row.Provider != models.CRMProviderTwenty || row.ConnectionID == nil {
		return nil, nil, errTwentyTargetUnavailable
	}
	target, err := s.repo.GetTwentyTarget(ctx, orgID)
	if err != nil || target == nil || target.State != models.TwentyTargetActive || target.ConnectionID == nil || *target.ConnectionID != *row.ConnectionID {
		return nil, nil, errTwentyTargetUnavailable
	}
	client, xerr := s.client(ctx, orgID, *row.ConnectionID)
	if xerr != nil {
		return nil, nil, xerr
	}
	return client, target, nil
}

func (s *CRMMode) Metadata(ctx context.Context, orgID uuid.UUID) (*models.CRMMetadata, *errx.Error) {
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	page, err := client.ListMetadata(ctx, 200, "")
	if err != nil {
		return nil, providerError(err)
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

func (s *CRMMode) Owners(ctx context.Context, orgID uuid.UUID) ([]models.CRMOwner, *errx.Error) {
	client, _, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	var owners []models.CRMOwner
	after := ""
	for i := 0; i < 20; i++ {
		page, err := client.ListWorkspaceMembers(ctx, 200, after)
		if err != nil {
			return nil, providerError(err)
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
	if err := s.repo.ReplaceOwners(ctx, orgID, models.CRMProviderTwenty, owners); err != nil {
		return nil, errx.InternalError()
	}
	out, err := s.repo.ListOwners(ctx, orgID, models.CRMProviderTwenty)
	if err != nil {
		return nil, errx.InternalError()
	}
	return out, nil
}

func (s *CRMMode) MapOwner(ctx context.Context, orgID uuid.UUID, externalID string, userID *uuid.UUID) *errx.Error {
	if err := s.repo.SetOwnerUser(ctx, orgID, models.CRMProviderTwenty, externalID, userID); err != nil {
		if errors.Is(err, repository.ErrCRMRecordNotFound) {
			return errx.New(errx.NotFound, "owner or member not found")
		}
		return errx.InternalError()
	}
	return nil
}

func (s *CRMMode) SyncHealth(ctx context.Context, orgID uuid.UUID) (*models.CRMSyncHealth, *errx.Error) {
	if !s.Active(ctx, orgID) {
		return nil, errTwentyTargetUnavailable
	}
	health, err := s.repo.SyncHealth(ctx, orgID, models.CRMProviderTwenty)
	if err != nil {
		return nil, errx.InternalError()
	}
	return health, nil
}

func (s *CRMMode) RetryFailed(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) (int64, *errx.Error) {
	n, err := s.repo.RetryFailedJobs(ctx, orgID, models.CRMProviderTwenty, ids)
	if err != nil {
		return 0, errx.InternalError()
	}
	return n, nil
}

func (s *CRMMode) DiscardFailed(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) (int64, *errx.Error) {
	n, err := s.repo.DiscardFailedJobs(ctx, orgID, models.CRMProviderTwenty, ids)
	if err != nil {
		return 0, errx.InternalError()
	}
	return n, nil
}

func (s *CRMMode) SyncNow(ctx context.Context, orgID uuid.UUID) *errx.Error {
	if !s.Active(ctx, orgID) {
		return errTwentyTargetUnavailable
	}
	if s.pull == nil {
		return errx.NewWithIdentifier(errx.Conflict, "crm_sync_scheduled", "Twenty sync runs automatically on the self-hosted consumer.")
	}
	if err := s.pull(ctx, orgID); err != nil {
		return providerError(err)
	}
	return nil
}

func providerError(err error) *errx.Error {
	if err == nil {
		return nil
	}
	return errx.NewWithIdentifier(errx.Conflict, "crm_provider_unavailable", "Twenty could not complete that request. Check the connection and try again.")
}

func (s *CRMMode) ContactView(ctx context.Context, orgID, contactID uuid.UUID) (*models.CRMContactView, *errx.Error) {
	if !s.Active(ctx, orgID) {
		return nil, errTwentyTargetUnavailable
	}
	rec, err := s.repo.GetContactRecord(ctx, orgID, contactID, models.CRMProviderTwenty)
	if err != nil {
		return nil, errx.InternalError()
	}
	if rec == nil {
		return &models.CRMContactView{Linked: false, Provider: models.CRMProviderTwenty}, nil
	}
	props := make([]models.CRMPropertyView, 0, len(rec.Properties))
	for k, v := range rec.Properties {
		if strings.TrimSpace(v) != "" {
			props = append(props, models.CRMPropertyView{Name: k, Label: k, Value: v})
		}
	}
	return &models.CRMContactView{
		Linked:     true,
		Provider:   models.CRMProviderTwenty,
		ExternalID: rec.ExternalID,
		Properties: props,
		SyncedAt:   &rec.SyncedAt,
	}, nil
}

func (s *CRMMode) RefreshContact(ctx context.Context, orgID, contactID uuid.UUID) (*models.CRMContactView, *errx.Error) {
	client, _, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	rec, err := s.repo.GetContactRecord(ctx, orgID, contactID, models.CRMProviderTwenty)
	if err != nil {
		return nil, errx.InternalError()
	}
	if rec == nil || rec.ExternalID == "" {
		return s.LinkContact(ctx, orgID, contactID)
	}
	extID, perr := uuid.Parse(rec.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return nil, errx.New(errx.Conflict, "Twenty contact link is invalid")
	}
	person, gerr := client.GetPerson(ctx, extID)
	if gerr != nil {
		return nil, providerError(gerr)
	}
	props := personProperties(person)
	if err := s.repo.UpsertContactRecord(ctx, &models.CRMContactRecord{
		OrganizationID: orgID,
		ContactID:      contactID,
		Provider:       models.CRMProviderTwenty,
		ExternalID:     person.ID.String(),
		Properties:     props,
		SyncedAt:       time.Now().UTC(),
	}); err != nil {
		return nil, errx.InternalError()
	}
	return s.ContactView(ctx, orgID, contactID)
}

func (s *CRMMode) LinkContact(ctx context.Context, orgID, contactID uuid.UUID) (*models.CRMContactView, *errx.Error) {
	client, _, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	if s.contacts == nil {
		return nil, errTwentyCRMDisabled
	}
	rows, xerr := s.contacts.GetByIDsAndOrganization(ctx, orgID, []uuid.UUID{contactID})
	if xerr != nil {
		return nil, xerr
	}
	if len(rows) == 0 || NormalizeEmail(rows[0].Email) == "" {
		return nil, errx.New(errx.BadRequest, "contact email is required to link a Twenty person")
	}
	person, err := client.FindPersonByPrimaryEmail(ctx, rows[0].Email)
	if err != nil {
		return nil, providerError(err)
	}
	if person == nil {
		return &models.CRMContactView{Linked: false, Provider: models.CRMProviderTwenty}, nil
	}
	if err := s.repo.UpsertContactRecord(ctx, &models.CRMContactRecord{
		OrganizationID: orgID,
		ContactID:      contactID,
		Provider:       models.CRMProviderTwenty,
		ExternalID:     person.ID.String(),
		Properties:     personProperties(*person),
		SyncedAt:       time.Now().UTC(),
	}); err != nil {
		return nil, errx.InternalError()
	}
	if err := s.repo.UpsertLink(ctx, &models.CRMExternalLink{
		OrganizationID: orgID,
		Provider:       models.CRMProviderTwenty,
		ObjectType:     "contact",
		LocalID:        contactID,
		ExternalID:     person.ID.String(),
	}); err != nil {
		return nil, errx.InternalError()
	}
	return s.ContactView(ctx, orgID, contactID)
}

func (s *CRMMode) UpdateContactRecord(ctx context.Context, orgID, contactID uuid.UUID, upd *models.UpdateCRMContact) (*models.CRMContactView, *errx.Error) {
	if upd == nil {
		return nil, errx.New(errx.BadRequest, "contact update payload is required")
	}
	client, _, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	rec, err := s.repo.GetContactRecord(ctx, orgID, contactID, models.CRMProviderTwenty)
	if err != nil {
		return nil, errx.InternalError()
	}
	if rec == nil || rec.ExternalID == "" {
		return nil, errx.New(errx.NotFound, "contact is not linked to a Twenty person")
	}
	extID, perr := uuid.Parse(rec.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return nil, errx.New(errx.Conflict, "Twenty contact link is invalid")
	}
	patch := PersonUpdate{}
	hasPatch := false
	if upd.OwnerExternalID != nil {
		rec.OwnerExternalID = strings.TrimSpace(*upd.OwnerExternalID)
	}
	if upd.LifecycleStage != nil {
		settings, serr := s.repo.GetSettings(ctx, orgID)
		if serr != nil {
			return nil, errx.InternalError()
		}
		if settings == nil || settings.Config.FieldMap["lifecycle_stage"] == "" {
			return nil, errx.New(errx.BadRequest, "lifecycle stage is not mapped for Twenty")
		}
		rec.LifecycleStage = strings.TrimSpace(*upd.LifecycleStage)
	}
	if upd.LeadStatus != nil {
		rec.LeadStatus = strings.TrimSpace(*upd.LeadStatus)
	}
	var person Person
	var gerr error
	if hasPatch {
		person, gerr = client.UpdatePerson(ctx, extID, patch)
	} else {
		person, gerr = client.GetPerson(ctx, extID)
	}
	if gerr != nil {
		return nil, providerError(gerr)
	}
	rec.Properties = personProperties(person)
	rec.SyncedAt = time.Now().UTC()
	if err := s.repo.UpsertContactRecord(ctx, rec); err != nil {
		return nil, errx.InternalError()
	}
	return s.ContactView(ctx, orgID, contactID)
}

func (s *CRMMode) EnqueuePush(ctx context.Context, orgID uuid.UUID, objectType string, localID uuid.UUID) {
	if !s.Active(ctx, orgID) || localID == uuid.Nil {
		return
	}
	_ = s.repo.EnqueueJob(ctx, &models.CRMSyncJob{
		OrganizationID: orgID,
		Provider:       models.CRMProviderTwenty,
		Kind:           "push_" + objectType,
		DedupeKey:      "push_" + objectType + ":" + localID.String(),
		Subject:        objectType,
		Payload:        map[string]any{"contact_id": localID.String()},
	})
}

func personProperties(person Person) map[string]string {
	return map[string]string{
		"primary_email": NormalizeEmail(person.Emails.PrimaryEmail),
		"first_name":    person.Name.FirstName,
		"last_name":     person.Name.LastName,
		"phone":         person.Phones.PrimaryPhoneNumber,
		"job_title":     person.JobTitle,
	}
}

var _ = fmt.Sprintf
