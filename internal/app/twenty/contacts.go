package twenty

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

func (s *Service) ContactView(ctx context.Context, orgID, contactID uuid.UUID) (*models.CRMContactView, *errx.Error) {
	o, xerr := s.mustResolve(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	rec, err := s.d.Repo.GetContactRecord(ctx, orgID, contactID, provider)
	if err != nil {
		return nil, errx.InternalError()
	}
	if rec == nil {
		return &models.CRMContactView{Linked: false, Provider: provider}, nil
	}
	props := make([]models.CRMPropertyView, 0, len(o.Config.DisplayProperties)+len(rec.Properties))
	seenProps := make(map[string]struct{}, len(o.Config.DisplayProperties))
	for _, name := range o.Config.DisplayProperties {
		if v := strings.TrimSpace(rec.Properties[name]); v != "" {
			props = append(props, models.CRMPropertyView{Name: name, Label: name, Value: v})
			seenProps[name] = struct{}{}
		}
	}
	if len(props) == 0 {
		for _, k := range []string{"primary_email", "first_name", "last_name", "phone", "job_title"} {
			if v := strings.TrimSpace(rec.Properties[k]); v != "" {
				props = append(props, models.CRMPropertyView{Name: k, Label: k, Value: v})
				seenProps[k] = struct{}{}
			}
		}
		for k, v := range rec.Properties {
			if _, seen := seenProps[k]; !seen && strings.TrimSpace(v) != "" {
				props = append(props, models.CRMPropertyView{Name: k, Label: k, Value: v})
			}
		}
	}
	view := &models.CRMContactView{
		Linked:     true,
		Provider:   provider,
		ExternalID: rec.ExternalID,
		OptedOut:   rec.OptedOut,
		Properties: props,
		SyncedAt:   &rec.SyncedAt,
	}
	if o.Origin != "" && rec.ExternalID != "" {
		view.URL = o.Origin + "/object/person/" + rec.ExternalID
	}
	if rec.CompanyExternalID != "" || rec.CompanyName != "" || rec.CompanyDomain != "" {
		companyRef := &models.CRMCompanyRef{
			ExternalID: rec.CompanyExternalID,
			Name:       rec.CompanyName,
			Domain:     rec.CompanyDomain,
		}
		if o.Origin != "" && rec.CompanyExternalID != "" {
			companyRef.URL = o.Origin + "/object/company/" + rec.CompanyExternalID
		}
		view.Company = companyRef
	}
	if rec.OwnerExternalID != "" {
		view.Owner = &models.CRMOwner{ExternalID: rec.OwnerExternalID}
		if owners, oerr := s.d.Repo.ListOwners(ctx, orgID, provider); oerr == nil {
			for _, o := range owners {
				if o.ExternalID == rec.OwnerExternalID {
					view.Owner = &o
					break
				}
			}
		}
	}
	if rec.LifecycleStage != "" {
		view.LifecycleStage = &models.CRMOption{Value: rec.LifecycleStage, Label: rec.LifecycleStage}
	}
	if rec.LeadStatus != "" {
		view.LeadStatus = &models.CRMOption{Value: rec.LeadStatus, Label: rec.LeadStatus}
	}
	return view, nil
}

func (s *Service) debounce(ctx context.Context, key string, ttl time.Duration) bool {
	if s == nil || s.d.Cache == nil {
		return true
	}
	ok, err := s.d.Cache.SetNX(ctx, "twenty:db:"+key, "1", ttl).Result()
	return err != nil || ok
}

func (s *Service) clearDebounce(key string) {
	if s == nil || s.d.Cache == nil {
		return
	}
	_ = s.d.Cache.Del(context.Background(), "twenty:db:"+key).Err()
}

func (s *Service) RefreshContact(ctx context.Context, orgID, contactID uuid.UUID) (*models.CRMContactView, *errx.Error) {
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	rec, err := s.d.Repo.GetContactRecord(ctx, orgID, contactID, provider)
	if err != nil {
		return nil, errx.InternalError()
	}
	if rec == nil || rec.ExternalID == "" {
		dbKey := "lookup:" + contactID.String()
		if !s.debounce(ctx, dbKey, 5*time.Minute) {
			return s.ContactView(ctx, orgID, contactID)
		}
		view, lxerr := s.LinkContact(ctx, orgID, contactID)
		if lxerr != nil {
			s.clearDebounce(dbKey)
		}
		return view, lxerr
	}
	dbKey := "refresh:" + contactID.String()
	if !s.debounce(ctx, dbKey, time.Minute) {
		return s.ContactView(ctx, orgID, contactID)
	}
	extID, perr := uuid.Parse(rec.ExternalID)
	if perr != nil || extID == uuid.Nil {
		s.clearDebounce(dbKey)
		return nil, errx.New(errx.Conflict, "Twenty contact link is invalid")
	}
	person, gerr := client.GetPerson(ctx, extID)
	if gerr != nil {
		s.clearDebounce(dbKey)
		return nil, userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, gerr)
	}
	settings, _ := s.settingsRow(ctx, orgID)
	applyMappedPersonFields(rec, settings, person)
	rec.ExternalID = person.ID.String()
	rec.SyncedAt = time.Now().UTC()
	if err := s.d.Repo.UpsertContactRecord(ctx, rec); err != nil {
		s.clearDebounce(dbKey)
		return nil, errx.InternalError()
	}
	return s.ContactView(ctx, orgID, contactID)
}

func (s *Service) LinkContact(ctx context.Context, orgID, contactID uuid.UUID) (*models.CRMContactView, *errx.Error) {
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	if s.d.Contacts == nil {
		return nil, errx.InternalError()
	}
	rows, xerr := s.d.Contacts.GetByIDsAndOrganization(ctx, orgID, []uuid.UUID{contactID})
	if xerr != nil {
		return nil, xerr
	}
	if len(rows) == 0 || NormalizeEmail(rows[0].Email) == "" {
		return nil, errx.New(errx.BadRequest, "contact email is required to link a Twenty person")
	}
	person, err := client.FindPersonByPrimaryEmail(ctx, rows[0].Email)
	if err != nil {
		return nil, userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, err)
	}
	if person == nil {
		return &models.CRMContactView{Linked: false, Provider: provider}, nil
	}
	settings, _ := s.settingsRow(ctx, orgID)
	rec := &models.CRMContactRecord{
		OrganizationID: orgID,
		ContactID:      contactID,
		Provider:       provider,
		ExternalID:     person.ID.String(),
		SyncedAt:       time.Now().UTC(),
	}
	applyMappedPersonFields(rec, settings, *person)
	if err := s.d.Repo.UpsertContactRecord(ctx, rec); err != nil {
		return nil, errx.InternalError()
	}
	if err := s.d.Repo.UpsertLink(ctx, &models.CRMExternalLink{
		OrganizationID: orgID,
		Provider:       provider,
		ObjectType:     kindContact,
		LocalID:        contactID,
		ExternalID:     person.ID.String(),
	}); err != nil {
		return nil, errx.InternalError()
	}
	return s.ContactView(ctx, orgID, contactID)
}

func (s *Service) UpdateContactRecord(ctx context.Context, orgID, contactID uuid.UUID, upd *models.UpdateCRMContact) (*models.CRMContactView, *errx.Error) {
	if upd == nil {
		return nil, errx.New(errx.BadRequest, "contact update payload is required")
	}
	client, target, xerr := s.selectedClient(ctx, orgID)
	if xerr != nil {
		return nil, xerr
	}
	rec, err := s.d.Repo.GetContactRecord(ctx, orgID, contactID, provider)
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
	settings, serr := s.settingsRow(ctx, orgID)
	if serr != nil {
		return nil, errx.InternalError()
	}
	patch := PersonUpdate{CustomFields: map[string]any{}}
	hasPatch := false
	if upd.OwnerExternalID != nil {
		var prop string
		if settings != nil {
			prop = firstNonEmpty(strings.TrimSpace(settings.Config.FieldMap["owner"]), strings.TrimSpace(settings.Config.FieldMap["owner_id"]))
		}
		if prop == "" {
			return nil, errx.New(errx.BadRequest, "owner field is not mapped for Twenty")
		}
		owner := strings.TrimSpace(*upd.OwnerExternalID)
		rec.OwnerExternalID = owner
		patch.CustomFields[prop] = owner
		hasPatch = true
	}
	if upd.LifecycleStage != nil {
		if settings == nil || strings.TrimSpace(settings.Config.FieldMap["lifecycle_stage"]) == "" {
			return nil, errx.New(errx.BadRequest, "lifecycle stage is not mapped for Twenty")
		}
		stage := strings.TrimSpace(*upd.LifecycleStage)
		rec.LifecycleStage = stage
		patch.CustomFields[strings.TrimSpace(settings.Config.FieldMap["lifecycle_stage"])] = stage
		hasPatch = true
	}
	if upd.LeadStatus != nil {
		if settings == nil || strings.TrimSpace(settings.Config.FieldMap["lead_status"]) == "" {
			return nil, errx.New(errx.BadRequest, "lead status is not mapped for Twenty")
		}
		status := strings.TrimSpace(*upd.LeadStatus)
		rec.LeadStatus = status
		patch.CustomFields[strings.TrimSpace(settings.Config.FieldMap["lead_status"])] = status
		hasPatch = true
	}
	if len(patch.CustomFields) == 0 {
		patch.CustomFields = nil
	}
	var person Person
	var gerr error
	if hasPatch {
		person, gerr = client.UpdatePerson(ctx, extID, patch)
	} else {
		person, gerr = client.GetPerson(ctx, extID)
	}
	if gerr != nil {
		return nil, userErrorWithAuth(ctx, s.d.Connections, target.ConnectionID, gerr)
	}
	applyMappedPersonFields(rec, settings, person)
	rec.SyncedAt = time.Now().UTC()
	if err := s.d.Repo.UpsertContactRecord(ctx, rec); err != nil {
		return nil, errx.InternalError()
	}
	return s.ContactView(ctx, orgID, contactID)
}

func (s *Service) EnqueuePush(ctx context.Context, orgID uuid.UUID, objectType string, localID uuid.UUID) {
	if !s.authoritativeProviderSelected(ctx, orgID) || localID == uuid.Nil {
		return
	}
	var kind, payloadKey string
	switch objectType {
	case models.CRMObjectDeal:
		kind, payloadKey = models.CRMJobPushDeal, "local_id"
	case models.CRMObjectTask:
		kind, payloadKey = models.CRMJobPushTask, "local_id"
	case models.CRMObjectNote:
		kind, payloadKey = models.CRMJobPushNote, "local_id"
	case kindContact, kindPerson:
		kind, payloadKey = models.CRMJobPushContact, "contact_id"
	default:
		return
	}
	_ = s.d.Repo.EnqueueJob(ctx, &models.CRMSyncJob{
		OrganizationID: orgID,
		Provider:       provider,
		Kind:           kind,
		DedupeKey:      "twenty:" + objectType + ":" + localID.String(),
		Subject:        objectType,
		Payload:        map[string]any{payloadKey: localID.String()},
	})
}

func applyMappedPersonFields(rec *models.CRMContactRecord, settings *repository.CRMSettingsRow, person Person) {
	if rec == nil {
		return
	}
	if person.CompanyID != nil && *person.CompanyID != uuid.Nil {
		rec.CompanyExternalID = person.CompanyID.String()
	} else if person.CompanyIDPresent {
		rec.CompanyExternalID = ""
		rec.CompanyName = ""
		rec.CompanyDomain = ""
	}
	props := personProperties(person)
	if settings != nil && len(settings.Config.FieldMap) > 0 && len(person.RawFields) > 0 {
		readMapped := func(keys ...string) string {
			for _, k := range keys {
				prop := strings.TrimSpace(settings.Config.FieldMap[k])
				if prop == "" {
					continue
				}
				if raw, ok := person.RawFields[prop]; ok && raw != nil {
					val := strings.TrimSpace(fmt.Sprint(raw))
					if val != "" && val != "<nil>" {
						props[prop] = val
						return val
					}
				}
			}
			return ""
		}
		applyMapped := func(dst *string, keys ...string) {
			if v := readMapped(keys...); v != "" {
				*dst = v
				return
			}
			for _, k := range keys {
				prop := strings.TrimSpace(settings.Config.FieldMap[k])
				if prop == "" {
					continue
				}
				if _, present := person.RawFields[prop]; present {
					*dst = ""
					return
				}
			}
		}
		canPull := func(keys ...string) bool {
			if settings == nil || len(settings.Config.FieldDirection) == 0 {
				return true
			}
			for _, k := range keys {
				if settings.Config.FieldDirection[k] == models.CRMFieldPush {
					return false
				}
			}
			return true
		}
		if canPull("owner", "owner_id") {
			applyMapped(&rec.OwnerExternalID, "owner", "owner_id")
		}
		if canPull("lifecycle_stage") {
			applyMapped(&rec.LifecycleStage, "lifecycle_stage")
		}
		if canPull("lead_status") {
			applyMapped(&rec.LeadStatus, "lead_status")
		}
		if canPull("opted_out") {
			if optProp := strings.TrimSpace(settings.Config.FieldMap["opted_out"]); optProp != "" {
				if raw, present := person.RawFields[optProp]; present {
					rec.OptedOut = parseOptedOutValue(raw)
				}
			}
		}
	}
	rec.Properties = props
}

func personProperties(person Person) map[string]string {
	return map[string]string{
		"primary_email": NormalizeEmail(person.Emails.PrimaryEmail),
		"first_name":    person.Name.FirstName,
		"last_name":     person.Name.LastName,
		"phone":         formatPersonPhone(person.Phones),
		"job_title":     person.JobTitle,
	}
}

var (
	ErrScopeRequired = errors.New("twenty organization and target are required")
	ErrContactEmail  = errors.New("a valid primary contact email is required")
)

// ContactProjection is the only local data shape accepted by the standalone
// People service. Omitted fields are not sent to Twenty.
type ContactProjection struct {
	LocalID             uuid.UUID
	PrimaryEmail        string
	AdditionalEmails    []string
	AdditionalEmailsSet bool
	FirstName           *string
	LastName            *string
	Phone               *string
	JobTitle            *string
	CompanyID           *uuid.UUID
	LinkedInURL         *string
	CustomFields        map[string]any
}

// PeopleMutationResult reports a verified no-op, update, or create.
type PeopleMutationResult struct {
	LocalID  uuid.UUID
	RemoteID uuid.UUID
	Action   string
	Changed  bool
}

// PeopleClient is the narrow provider surface needed by this service.
type PeopleClient interface {
	FindPersonByPrimaryEmail(context.Context, string) (*Person, error)
	GetPerson(context.Context, uuid.UUID) (Person, error)
	UpdatePerson(context.Context, uuid.UUID, PersonUpdate) (Person, error)
	CreatePerson(context.Context, PersonCreate) (Person, error)
}

// PeopleLinkStore is an optional link resolver so UpsertPerson checks existing
// links before issuing a directory lookup.
type PeopleLinkStore interface {
	GetLinkByLocal(context.Context, uuid.UUID, models.CRMProvider, string, uuid.UUID) (*models.CRMExternalLink, error)
	UpsertLink(context.Context, *models.CRMExternalLink) error
}

// PeopleService is deliberately independent from the integration package. Both
// manual and event-driven callers use this same scoped operation boundary.
type PeopleService struct {
	Operations OperationStore
	Links      PeopleLinkStore
}

// UpsertPerson reconciles one contact against one verified target. It resolves
// existing links and pending operations first, updates only changed mapped
// fields on a verified active match, and never retries an ambiguous create as a
// second create.
func (s *PeopleService) UpsertPerson(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, client PeopleClient, contact ContactProjection, configurationRevision int64) (PeopleMutationResult, error) {
	if orgID == uuid.Nil || target == nil || target.OrganizationID != orgID || target.Generation <= 0 ||
		target.State != models.TwentyTargetActive || client == nil || s == nil || s.Operations == nil {
		return PeopleMutationResult{}, ErrScopeRequired
	}
	wantEmail := NormalizeEmail(contact.PrimaryEmail)
	if contact.LocalID == uuid.Nil || wantEmail == "" || !strings.Contains(wantEmail, "@") {
		return PeopleMutationResult{}, ErrContactEmail
	}
	if configurationRevision <= 0 {
		configurationRevision = 1
	}

	// 1. Check existing link before scanning or creating.
	var remote *Person
	if s.Links != nil {
		link, lerr := s.Links.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, kindContact, contact.LocalID)
		if lerr != nil {
			return PeopleMutationResult{}, lerr
		}
		if link != nil && link.ExternalID != "" {
			linkedID, perr := uuid.Parse(link.ExternalID)
			if perr != nil || linkedID == uuid.Nil {
				return PeopleMutationResult{}, ErrOperationNeedsReview
			}
			fetched, gerr := client.GetPerson(ctx, linkedID)
			if gerr != nil {
				return PeopleMutationResult{}, gerr
			}
			if fetched.DeletedAt != nil {
				return PeopleMutationResult{}, fmt.Errorf("%w: linked person is archived", ErrOperationNeedsReview)
			}
			if NormalizeEmail(fetched.Emails.PrimaryEmail) != "" && NormalizeEmail(fetched.Emails.PrimaryEmail) != wantEmail {
				return PeopleMutationResult{}, fmt.Errorf("%w: linked person email differs from local contact", ErrOperationNeedsReview)
			}
			remote = &fetched
		}
	}

	// 2. If unlinked, perform GET-first exact primary-email lookup.
	if remote == nil {
		found, err := client.FindPersonByPrimaryEmail(ctx, wantEmail)
		if err != nil {
			return PeopleMutationResult{}, err
		}
		if found != nil {
			if found.DeletedAt != nil {
				return PeopleMutationResult{}, fmt.Errorf("%w: matched person is archived", ErrOperationNeedsReview)
			}
			remote = found
		}
	}

	if remote != nil {
		patch := personPatch(contact, *remote)
		if patch == nil {
			if err := s.saveLink(ctx, orgID, contact.LocalID, remote.ID); err != nil {
				return PeopleMutationResult{}, err
			}
			return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: remote.ID, Action: "confirmed", Changed: false}, nil
		}
		updated, err := client.UpdatePerson(ctx, remote.ID, *patch)
		if err != nil {
			return PeopleMutationResult{}, err
		}
		if err := s.saveLink(ctx, orgID, contact.LocalID, updated.ID); err != nil {
			return PeopleMutationResult{}, err
		}
		return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: updated.ID, Action: "updated", Changed: true}, nil
	}

	// 3. Confirmed absence: consult/prepare durable operation ledger.
	engine := &OperationEngine{Store: s.Operations}
	op, err := s.Operations.PrepareTwentyOperation(ctx, orgID, target.Generation, configurationRevision, kindPerson, contact.LocalID)
	if err != nil {
		return PeopleMutationResult{}, err
	}
	if op.State == models.TwentyOperationCompleted && op.ExternalID != nil && *op.ExternalID != uuid.Nil {
		fetched, ferr := client.GetPerson(ctx, *op.ExternalID)
		if ferr != nil {
			if errors.Is(ferr, ErrPersonNotFound) {
				return PeopleMutationResult{}, fmt.Errorf("%w: completed person is missing", ErrOperationNeedsReview)
			}
			return PeopleMutationResult{}, ferr
		}
		if fetched.DeletedAt != nil {
			return PeopleMutationResult{}, fmt.Errorf("%w: completed person is archived", ErrOperationNeedsReview)
		}
		if NormalizeEmail(fetched.Emails.PrimaryEmail) != wantEmail {
			return PeopleMutationResult{}, fmt.Errorf("%w: completed person email differs from local contact", ErrOperationNeedsReview)
		}
		patch := personPatch(contact, fetched)
		if patch == nil {
			if err := s.saveLink(ctx, orgID, contact.LocalID, fetched.ID); err != nil {
				return PeopleMutationResult{}, err
			}
			return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: fetched.ID, Action: "confirmed", Changed: false}, nil
		}
		updated, uerr := client.UpdatePerson(ctx, fetched.ID, *patch)
		if uerr != nil {
			return PeopleMutationResult{}, uerr
		}
		if err := s.saveLink(ctx, orgID, contact.LocalID, updated.ID); err != nil {
			return PeopleMutationResult{}, err
		}
		return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: updated.ID, Action: "updated", Changed: true}, nil
	}
	if op.State == models.TwentyOperationDispatchedUnknown {
		res, rerr := engine.Reconcile(ctx, op, peopleOperationProvider{client: client})
		if rerr != nil {
			return PeopleMutationResult{}, rerr
		}
		if res.RemoteID != nil && *res.RemoteID != uuid.Nil {
			if err := s.saveLink(ctx, orgID, contact.LocalID, *res.RemoteID); err != nil {
				return PeopleMutationResult{}, err
			}
			return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: *res.RemoteID, Action: "confirmed", Changed: false}, nil
		}
		return PeopleMutationResult{}, ErrOperationNeedsReview
	}
	if op.State == models.TwentyOperationRemoteIdentified && op.ExternalID != nil && *op.ExternalID != uuid.Nil {
		res, ierr := engine.Identify(ctx, op, *op.ExternalID)
		if ierr != nil {
			return PeopleMutationResult{}, ierr
		}
		if err := s.saveLink(ctx, orgID, contact.LocalID, *res.RemoteID); err != nil {
			return PeopleMutationResult{}, err
		}
		return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: *res.RemoteID, Action: "confirmed", Changed: false}, nil
	}
	if op.State != models.TwentyOperationPrepared {
		return PeopleMutationResult{}, ErrOperationNeedsReview
	}

	reservedID := op.ID
	input := PersonCreate{
		ID:     &reservedID,
		Emails: PersonEmails{PrimaryEmail: wantEmail, AdditionalEmails: append([]string(nil), contact.AdditionalEmails...)},
	}
	if contact.FirstName != nil || contact.LastName != nil {
		input.Name = PersonName{FirstName: valueOrEmpty(contact.FirstName), LastName: valueOrEmpty(contact.LastName)}
	}
	if contact.Phone != nil {
		if phones, ok := parsePersonPhones(*contact.Phone); ok {
			input.Phones = &phones
		}
	}
	if contact.JobTitle != nil {
		input.JobTitle = strings.TrimSpace(*contact.JobTitle)
	}
	result, err := engine.DispatchUnknown(ctx, op, peopleOperationProvider{client: client}, input)
	if err != nil {
		return PeopleMutationResult{}, err
	}
	if result.RemoteID == nil || *result.RemoteID == uuid.Nil {
		return PeopleMutationResult{}, errors.New("Twenty create was not confirmed")
	}
	if err := s.saveLink(ctx, orgID, contact.LocalID, *result.RemoteID); err != nil {
		return PeopleMutationResult{}, err
	}
	return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: *result.RemoteID, Action: "created", Changed: true}, nil
}

func (s *PeopleService) saveLink(ctx context.Context, orgID, localID, remoteID uuid.UUID) error {
	if s.Links == nil || localID == uuid.Nil || remoteID == uuid.Nil {
		return nil
	}
	return s.Links.UpsertLink(ctx, &models.CRMExternalLink{
		OrganizationID: orgID,
		Provider:       models.CRMProviderTwenty,
		ObjectType:     kindContact,
		LocalID:        localID,
		ExternalID:     remoteID.String(),
	})
}

type peopleOperationProvider struct{ client PeopleClient }

func (p peopleOperationProvider) Create(ctx context.Context, _ string, input any) (uuid.UUID, error) {
	create, ok := input.(PersonCreate)
	if !ok {
		return uuid.Nil, errors.New("invalid Twenty person create input")
	}
	person, err := p.client.CreatePerson(ctx, create)
	if err != nil {
		return uuid.Nil, err
	}
	return person.ID, nil
}

func (p peopleOperationProvider) FindByOperation(ctx context.Context, objectKind string, operationID uuid.UUID) (uuid.UUID, bool, error) {
	if objectKind != kindPerson || operationID == uuid.Nil {
		return uuid.Nil, false, errors.New("invalid Twenty person recovery identity")
	}
	person, err := p.client.GetPerson(ctx, operationID)
	if err != nil {
		if errors.Is(err, ErrPersonNotFound) {
			return uuid.Nil, false, nil
		}
		return uuid.Nil, false, err
	}
	if person.ID != operationID {
		return uuid.Nil, false, errors.New("Twenty person recovery returned the wrong id")
	}
	return person.ID, true, nil
}

func personPatch(contact ContactProjection, remote Person) *PersonUpdate {
	patch := &PersonUpdate{}
	changed := false
	if contact.FirstName != nil && strings.TrimSpace(*contact.FirstName) != remote.Name.FirstName {
		name := remote.Name
		name.FirstName = strings.TrimSpace(*contact.FirstName)
		patch.Name = &name
		changed = true
	}
	if contact.LastName != nil && strings.TrimSpace(*contact.LastName) != remote.Name.LastName {
		name := remote.Name
		if patch.Name != nil {
			name = *patch.Name
		}
		name.LastName = strings.TrimSpace(*contact.LastName)
		patch.Name = &name
		changed = true
	}
	if contact.Phone != nil {
		if parsed, ok := parsePersonPhones(*contact.Phone); ok && !samePersonPhones(parsed, remote.Phones) {
			phones := remote.Phones
			phones.PrimaryPhoneNumber = parsed.PrimaryPhoneNumber
			phones.PrimaryPhoneCountryCode = parsed.PrimaryPhoneCountryCode
			phones.PrimaryPhoneCallingCode = parsed.PrimaryPhoneCallingCode
			patch.Phones = &phones
			changed = true
		}
	}
	if contact.JobTitle != nil && strings.TrimSpace(*contact.JobTitle) != remote.JobTitle {
		job := strings.TrimSpace(*contact.JobTitle)
		patch.JobTitle = &job
		changed = true
	}
	if contact.AdditionalEmailsSet || len(contact.AdditionalEmails) > 0 {
		wantAdd := normalizeEmailList(contact.AdditionalEmails)
		haveAdd := normalizeEmailList(remote.Emails.AdditionalEmails)
		if !stringSlicesEqual(wantAdd, haveAdd) {
			emails := remote.Emails
			emails.AdditionalEmails = wantAdd
			patch.Emails = &emails
			changed = true
		}
	}
	if !changed {
		return nil
	}
	return patch
}

func normalizeEmailList(in []string) []string {
	out := make([]string, 0, len(in))
	seen := make(map[string]struct{}, len(in))
	for _, raw := range in {
		e := NormalizeEmail(raw)
		if e == "" {
			continue
		}
		if _, ok := seen[e]; ok {
			continue
		}
		seen[e] = struct{}{}
		out = append(out, e)
	}
	return out
}

func stringSlicesEqual(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func valueOrEmpty(value *string) string {
	if value == nil {
		return ""
	}
	return strings.TrimSpace(*value)
}

func parseOptedOutValue(raw any) bool {
	switch v := raw.(type) {
	case bool:
		return v
	case string:
		return strings.EqualFold(strings.TrimSpace(v), "true") || strings.TrimSpace(v) == "1"
	default:
		return false
	}
}
