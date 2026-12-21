package twenty

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

func (s *Service) ContactView(ctx context.Context, orgID, contactID uuid.UUID) (*models.CRMContactView, *errx.Error) {
	if !s.Active(ctx, orgID) {
		return nil, errTwentyTargetUnavailable
	}
	rec, err := s.d.Repo.GetContactRecord(ctx, orgID, contactID, provider)
	if err != nil {
		return nil, errx.InternalError()
	}
	if rec == nil {
		return &models.CRMContactView{Linked: false, Provider: provider}, nil
	}
	props := make([]models.CRMPropertyView, 0, len(rec.Properties))
	for k, v := range rec.Properties {
		if strings.TrimSpace(v) != "" {
			props = append(props, models.CRMPropertyView{Name: k, Label: k, Value: v})
		}
	}
	view := &models.CRMContactView{
		Linked:     true,
		Provider:   provider,
		ExternalID: rec.ExternalID,
		Properties: props,
		SyncedAt:   &rec.SyncedAt,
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
		return s.LinkContact(ctx, orgID, contactID)
	}
	extID, perr := uuid.Parse(rec.ExternalID)
	if perr != nil || extID == uuid.Nil {
		return nil, errx.New(errx.Conflict, "Twenty contact link is invalid")
	}
	person, gerr := client.GetPerson(ctx, extID)
	if gerr != nil {
		if target != nil && target.ConnectionID != nil {
			markTwentyAuthError(ctx, s.d.Connections, *target.ConnectionID, gerr)
		}
		return nil, userError(gerr)
	}
	settings, _ := s.settingsRow(ctx, orgID)
	applyMappedPersonFields(rec, settings, person)
	rec.ExternalID = person.ID.String()
	rec.SyncedAt = time.Now().UTC()
	if err := s.d.Repo.UpsertContactRecord(ctx, rec); err != nil {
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
		if target != nil && target.ConnectionID != nil {
			markTwentyAuthError(ctx, s.d.Connections, *target.ConnectionID, err)
		}
		return nil, userError(err)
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
		ObjectType:     "contact",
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
		owner := strings.TrimSpace(*upd.OwnerExternalID)
		rec.OwnerExternalID = owner
		if settings != nil {
			if prop := strings.TrimSpace(settings.Config.FieldMap["owner"]); prop != "" {
				patch.CustomFields[prop] = owner
				hasPatch = true
			}
		}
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
		if target != nil && target.ConnectionID != nil {
			markTwentyAuthError(ctx, s.d.Connections, *target.ConnectionID, gerr)
		}
		return nil, userError(gerr)
	}
	applyMappedPersonFields(rec, settings, person)
	rec.SyncedAt = time.Now().UTC()
	if err := s.d.Repo.UpsertContactRecord(ctx, rec); err != nil {
		return nil, errx.InternalError()
	}
	return s.ContactView(ctx, orgID, contactID)
}

func (s *Service) EnqueuePush(ctx context.Context, orgID uuid.UUID, objectType string, localID uuid.UUID) {
	if !s.activeAuthoritative(ctx, orgID) || localID == uuid.Nil {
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
	case "contact", "person":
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
		applyMapped(&rec.OwnerExternalID, "owner", "owner_id")
		applyMapped(&rec.LifecycleStage, "lifecycle_stage")
		applyMapped(&rec.LeadStatus, "lead_status")
	}
	rec.Properties = props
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
