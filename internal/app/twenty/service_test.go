package twenty

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
)

type peopleTestStore struct {
	operation *models.TwentyOperation
	states    []models.TwentyOperationState
}

func (s *peopleTestStore) PrepareTwentyOperation(_ context.Context, orgID uuid.UUID, generation, revision int64, kind string, localID uuid.UUID) (*models.TwentyOperation, error) {
	if s.operation == nil {
		s.operation = &models.TwentyOperation{ID: uuid.New(), OrganizationID: orgID, Generation: generation, ConfigurationRev: revision, ObjectKind: kind, LocalOperationID: localID, State: models.TwentyOperationPrepared}
	}
	copy := *s.operation
	return &copy, nil
}

func (s *peopleTestStore) AdvanceTwentyOperation(_ context.Context, _ uuid.UUID, _ uuid.UUID, _, _ int64, from, to models.TwentyOperationState, externalID *uuid.UUID, _, _ string) (bool, error) {
	if s.operation == nil || s.operation.State != from {
		return false, nil
	}
	s.operation.State = to
	s.operation.ExternalID = externalID
	s.states = append(s.states, to)
	return true, nil
}

func (s *peopleTestStore) ClaimTwentyOperation(context.Context, uuid.UUID, uuid.UUID, time.Duration) (bool, error) {
	return true, nil
}

func (s *peopleTestStore) ReleaseTwentyOperationClaim(context.Context, uuid.UUID, uuid.UUID) error {
	return nil
}

type peopleTestClient struct {
	person      *Person
	finds       int
	updates     int
	creates     int
	gets        int
	lastGetID   uuid.UUID
	lastCreate  PersonCreate
	lastUpdate  PersonUpdate
	createError error
}

func (c *peopleTestClient) FindPersonByPrimaryEmail(context.Context, string) (*Person, error) {
	c.finds++
	return c.person, nil
}
func (c *peopleTestClient) GetPerson(_ context.Context, id uuid.UUID) (Person, error) {
	c.gets++
	c.lastGetID = id
	if c.person == nil || c.person.ID != id {
		return Person{}, ErrPersonNotFound
	}
	return *c.person, nil
}
func (c *peopleTestClient) UpdatePerson(_ context.Context, id uuid.UUID, update PersonUpdate) (Person, error) {
	c.updates++
	c.lastUpdate = update
	if c.person == nil || c.person.ID != id {
		return Person{}, errors.New("missing test person")
	}
	return *c.person, nil
}
func (c *peopleTestClient) CreatePerson(_ context.Context, input PersonCreate) (Person, error) {
	c.creates++
	c.lastCreate = input
	if c.createError != nil {
		return Person{}, c.createError
	}
	if input.ID != nil {
		return Person{ID: *input.ID}, nil
	}
	return Person{ID: uuid.New()}, nil
}

func activeTarget(orgID uuid.UUID) *models.TwentyTargetBinding {
	return &models.TwentyTargetBinding{OrganizationID: orgID, Generation: 3, State: models.TwentyTargetActive}
}

func TestPeopleServiceConfirmsUnchangedPersonWithoutMutation(t *testing.T) {
	orgID := uuid.New()
	client := &peopleTestClient{person: &Person{ID: uuid.New(), Emails: PersonEmails{PrimaryEmail: "ada@example.test"}, Name: PersonName{FirstName: "Ada"}}}
	first := "Ada"
	result, err := (&PeopleService{Operations: &peopleTestStore{}}).UpsertPerson(context.Background(), orgID, activeTarget(orgID), client, ContactProjection{LocalID: uuid.New(), PrimaryEmail: " ADA@example.test ", FirstName: &first}, 1)
	if err != nil || result.Action != "confirmed" || result.Changed || client.updates != 0 || client.creates != 0 {
		t.Fatalf("unexpected unchanged result: %+v err=%v client=%+v", result, err, client)
	}
}

func TestPeopleServiceUpdatesOnlyChangedFields(t *testing.T) {
	orgID := uuid.New()
	client := &peopleTestClient{person: &Person{ID: uuid.New(), Emails: PersonEmails{PrimaryEmail: "ada@example.test"}, Name: PersonName{FirstName: "Ada", LastName: "Lovelace"}}}
	last := "Byron"
	result, err := (&PeopleService{Operations: &peopleTestStore{}}).UpsertPerson(context.Background(), orgID, activeTarget(orgID), client, ContactProjection{LocalID: uuid.New(), PrimaryEmail: "ada@example.test", LastName: &last}, 2)
	if err != nil || result.Action != "updated" || client.updates != 1 || client.lastUpdate.Name == nil || client.lastUpdate.Name.FirstName != "Ada" || client.lastUpdate.Name.LastName != "Byron" {
		t.Fatalf("unexpected update result: %+v err=%v update=%+v", result, err, client.lastUpdate)
	}
}

func TestPeopleServiceCreateUsesDurableDispatchBoundary(t *testing.T) {
	orgID := uuid.New()
	store := &peopleTestStore{}
	client := &peopleTestClient{}
	result, err := (&PeopleService{Operations: store}).UpsertPerson(context.Background(), orgID, activeTarget(orgID), client, ContactProjection{LocalID: uuid.New(), PrimaryEmail: "q@example.test"}, 4)
	if err != nil || result.Action != "created" || client.creates != 1 || client.lastCreate.ID == nil || *client.lastCreate.ID != store.operation.ID || len(store.states) != 3 || store.states[0] != models.TwentyOperationDispatchedUnknown || store.states[1] != models.TwentyOperationRemoteIdentified || store.states[2] != models.TwentyOperationCompleted {
		t.Fatalf("unexpected create result: %+v err=%v creates=%d input=%+v states=%v", result, err, client.creates, client.lastCreate, store.states)
	}
}

func TestPeopleServiceRequiresActiveScopedTarget(t *testing.T) {
	orgID := uuid.New()
	client := &peopleTestClient{}
	_, err := (&PeopleService{Operations: &peopleTestStore{}}).UpsertPerson(context.Background(), orgID, &models.TwentyTargetBinding{OrganizationID: uuid.New(), Generation: 1, State: models.TwentyTargetActive}, client, ContactProjection{LocalID: uuid.New(), PrimaryEmail: "q@example.test"}, 1)
	if !errors.Is(err, ErrScopeRequired) {
		t.Fatalf("error = %v, want scope refusal", err)
	}
}
