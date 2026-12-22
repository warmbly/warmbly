package twenty

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
)

type operationStoreFake struct {
	op       *models.TwentyOperation
	advances []models.TwentyOperationState
	fenced   bool
}

func (s *operationStoreFake) PrepareTwentyOperation(_ context.Context, orgID uuid.UUID, generation, revision int64, kind string, localID uuid.UUID) (*models.TwentyOperation, error) {
	if s.op != nil {
		return s.op, nil
	}
	s.op = &models.TwentyOperation{ID: uuid.New(), OrganizationID: orgID, Generation: generation, ConfigurationRev: revision, ObjectKind: kind, LocalOperationID: localID, State: models.TwentyOperationPrepared}
	return s.op, nil
}

func (s *operationStoreFake) AdvanceTwentyOperation(_ context.Context, _ uuid.UUID, _ uuid.UUID, _ int64, _ int64, from, to models.TwentyOperationState, externalID *uuid.UUID, phase, code string) (bool, error) {
	if s.fenced || s.op == nil || s.op.State != from {
		return false, nil
	}
	s.op.State = to
	s.op.ExternalID = externalID
	s.op.Phase = phase
	s.op.LastErrorCode = code
	s.advances = append(s.advances, to)
	return true, nil
}

func (s *operationStoreFake) ClaimTwentyOperation(context.Context, uuid.UUID, uuid.UUID, time.Duration) (bool, error) {
	return true, nil
}

func (s *operationStoreFake) ReleaseTwentyOperationClaim(context.Context, uuid.UUID, uuid.UUID) error {
	return nil
}

type operationProviderFake struct {
	creates int
	remote  uuid.UUID
	found   bool
	err     error
	findID  uuid.UUID
}

func (p *operationProviderFake) Create(context.Context, string, any) (uuid.UUID, error) {
	p.creates++
	if p.err != nil {
		return uuid.Nil, p.err
	}
	return p.remote, nil
}

func (p *operationProviderFake) FindByOperation(_ context.Context, _ string, id uuid.UUID) (uuid.UUID, bool, error) {
	p.findID = id
	return p.remote, p.found, p.err
}

func TestOperationEngineStableIdentityAndCompletion(t *testing.T) {
	store := &operationStoreFake{}
	engine := &OperationEngine{Store: store}
	localID := uuid.New()
	prepared, err := engine.Prepare(context.Background(), uuid.New(), 3, 7, "person", localID)
	if err != nil {
		t.Fatal(err)
	}
	again, err := engine.Prepare(context.Background(), store.op.OrganizationID, 3, 7, "person", localID)
	if err != nil || again.ID != prepared.ID {
		t.Fatalf("operation identity changed across retry: %+v, %v", again, err)
	}

	remoteID := uuid.New()
	provider := &operationProviderFake{remote: remoteID}
	result, err := engine.DispatchUnknown(context.Background(), store.op, provider, map[string]string{"email": "person@example.test"})
	if err != nil {
		t.Fatal(err)
	}
	if provider.creates != 1 || result.State != models.TwentyOperationCompleted || result.RemoteID == nil || *result.RemoteID != remoteID {
		t.Fatalf("unexpected completed operation: %+v, creates=%d", result, provider.creates)
	}
}

func TestOperationEngineDoesNotCreateAfterDispatchUnknown(t *testing.T) {
	operationID := uuid.New()
	store := &operationStoreFake{op: &models.TwentyOperation{ID: operationID, OrganizationID: uuid.New(), Generation: 1, ConfigurationRev: 2, ObjectKind: "person", LocalOperationID: uuid.New(), State: models.TwentyOperationDispatchedUnknown}}
	engine := &OperationEngine{Store: store}
	provider := &operationProviderFake{remote: uuid.New(), found: false}
	result, err := engine.Reconcile(context.Background(), store.op, provider)
	if !errors.Is(err, ErrOperationNeedsReview) || result.State != models.TwentyOperationNeedsReview || provider.creates != 0 || provider.findID != operationID {
		t.Fatalf("unknown operation was retried unsafely: result=%+v err=%v creates=%d find_id=%s", result, err, provider.creates, provider.findID)
	}

	provider.found = true
	provider.remote = uuid.New()
	store.op.State = models.TwentyOperationDispatchedUnknown
	result, err = engine.Reconcile(context.Background(), store.op, provider)
	if err != nil || result.State != models.TwentyOperationCompleted || provider.creates != 0 {
		t.Fatalf("identified operation did not converge without create: result=%+v err=%v creates=%d", result, err, provider.creates)
	}
}

func TestOperationEngineFencesBeforeProviderCall(t *testing.T) {
	store := &operationStoreFake{op: &models.TwentyOperation{ID: uuid.New(), OrganizationID: uuid.New(), Generation: 4, ConfigurationRev: 9, ObjectKind: "company", LocalOperationID: uuid.New(), State: models.TwentyOperationPrepared}, fenced: true}
	engine := &OperationEngine{Store: store}
	provider := &operationProviderFake{remote: uuid.New()}
	_, err := engine.DispatchUnknown(context.Background(), store.op, provider, nil)
	if !errors.Is(err, ErrOperationFenced) || provider.creates != 0 {
		t.Fatalf("provider was called after fencing: err=%v creates=%d", err, provider.creates)
	}
}
