package twenty

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
)

var (
	ErrTwentyScopeRequired = errors.New("Twenty organization and target are required")
	ErrTwentyContactEmail  = errors.New("a valid primary contact email is required")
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
		return PeopleMutationResult{}, ErrTwentyScopeRequired
	}
	wantEmail := NormalizeEmail(contact.PrimaryEmail)
	if contact.LocalID == uuid.Nil || wantEmail == "" || !strings.Contains(wantEmail, "@") {
		return PeopleMutationResult{}, ErrTwentyContactEmail
	}
	if configurationRevision <= 0 {
		configurationRevision = 1
	}

	// 1. Check existing link before scanning or creating.
	var remote *Person
	if s.Links != nil {
		link, lerr := s.Links.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, "contact", contact.LocalID)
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
	op, err := s.Operations.PrepareTwentyOperation(ctx, orgID, target.Generation, configurationRevision, "person", contact.LocalID)
	if err != nil {
		return PeopleMutationResult{}, err
	}
	if op.State == models.TwentyOperationCompleted && op.ExternalID != nil && *op.ExternalID != uuid.Nil {
		if err := s.saveLink(ctx, orgID, contact.LocalID, *op.ExternalID); err != nil {
			return PeopleMutationResult{}, err
		}
		return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: *op.ExternalID, Action: "confirmed", Changed: false}, nil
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
		input.Phones = PersonPhones{PrimaryPhoneNumber: strings.TrimSpace(*contact.Phone)}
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
		ObjectType:     "contact",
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
	if objectKind != "person" || operationID == uuid.Nil {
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
	if contact.Phone != nil && strings.TrimSpace(*contact.Phone) != remote.Phones.PrimaryPhoneNumber {
		phones := remote.Phones
		phones.PrimaryPhoneNumber = strings.TrimSpace(*contact.Phone)
		patch.Phones = &phones
		changed = true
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
