package twenty

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/twentyrest"
)

var (
	ErrOperationFenced      = errors.New("Twenty operation is fenced by target or configuration revision")
	ErrOperationState       = errors.New("invalid Twenty operation state transition")
	ErrOperationNeedsReview = errors.New("Twenty operation needs reconciliation before retry")
)

// OperationStore is the durable, target-bound portion of the Twenty adapter.
// Implementations must make Prepare and Advance compare-and-swap operations.
type OperationStore interface {
	PrepareTwentyOperation(context.Context, uuid.UUID, int64, int64, string, uuid.UUID) (*models.TwentyOperation, error)
	AdvanceTwentyOperation(context.Context, uuid.UUID, uuid.UUID, int64, int64, models.TwentyOperationState, models.TwentyOperationState, *uuid.UUID, string, string) (bool, error)
	ClaimTwentyOperation(context.Context, uuid.UUID, uuid.UUID, time.Duration) (bool, error)
	ReleaseTwentyOperationClaim(context.Context, uuid.UUID, uuid.UUID) error
}

// OperationProvider is deliberately smaller than Client. Reconciliation reads
// an object by a verified identity and is never allowed to create one.
type OperationProvider interface {
	Create(context.Context, string, any) (uuid.UUID, error)
	FindByOperation(context.Context, string, uuid.UUID) (uuid.UUID, bool, error)
}

// OperationResult is safe to return after every durable phase boundary.
type OperationResult struct {
	ID       uuid.UUID                   `json:"id"`
	State    models.TwentyOperationState `json:"state"`
	RemoteID *uuid.UUID                  `json:"remote_id,omitempty"`
}

// OperationEngine owns the non-idempotent boundary for one target generation.
type OperationEngine struct {
	Store OperationStore
}

// Prepare records the stable operation identity before any provider call. The
// same local operation ID remains stable across retries and credential rotation.
func (e *OperationEngine) Prepare(ctx context.Context, orgID uuid.UUID, generation, configurationRevision int64, objectKind string, localOperationID uuid.UUID) (*OperationResult, error) {
	if e == nil || e.Store == nil {
		return nil, errors.New("Twenty operation store is required")
	}
	op, err := e.Store.PrepareTwentyOperation(ctx, orgID, generation, configurationRevision, objectKind, localOperationID)
	if err != nil {
		return nil, err
	}
	if op == nil || op.ID == uuid.Nil {
		return nil, errors.New("Twenty operation store returned no operation id")
	}
	return operationResult(op), nil
}

// DispatchUnknown is the only entry point that may cross the create boundary.
// It first CASes prepared -> dispatched_unknown. If that CAS loses, no create
// is attempted, including after a process restart or credential rotation.
func (e *OperationEngine) DispatchUnknown(ctx context.Context, op *models.TwentyOperation, provider OperationProvider, payload any) (*OperationResult, error) {
	if op == nil || provider == nil {
		return nil, errors.New("Twenty operation and provider are required")
	}
	if op.State != models.TwentyOperationPrepared {
		return operationResult(op), ErrOperationNeedsReview
	}
	claimToken := uuid.New()
	claimed, cerr := e.Store.ClaimTwentyOperation(ctx, op.ID, claimToken, 45*time.Second)
	if cerr != nil {
		return nil, cerr
	}
	if !claimed {
		return operationResult(op), ErrOperationNeedsReview
	}
	defer func() {
		rctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = e.Store.ReleaseTwentyOperationClaim(rctx, op.ID, claimToken)
	}()
	ok, err := e.Store.AdvanceTwentyOperation(ctx, op.OrganizationID, op.ID, op.Generation, op.ConfigurationRev,
		op.State, models.TwentyOperationDispatchedUnknown, nil, "dispatch", "")
	if err != nil {
		return nil, err
	}
	if !ok {
		return nil, ErrOperationFenced
	}
	op.State = models.TwentyOperationDispatchedUnknown
	op.Phase = "dispatch"
	remoteID, err := provider.Create(ctx, op.ObjectKind, payload)
	if err != nil {
		if isDefiniteNonCreate(err) {
			code := "provider_" + safeErrorCode(err)
			ok, resetErr := e.Store.AdvanceTwentyOperation(ctx, op.OrganizationID, op.ID, op.Generation, op.ConfigurationRev,
				op.State, models.TwentyOperationPrepared, nil, "prepared", code)
			if resetErr != nil {
				return nil, resetErr
			}
			if !ok {
				return nil, ErrOperationFenced
			}
			op.State = models.TwentyOperationPrepared
			op.Phase = "prepared"
			op.LastErrorCode = code
			return operationResult(op), err
		}
		return e.markUnknown(ctx, op, err)
	}
	return e.Identify(ctx, op, remoteID)
}

func isDefiniteNonCreate(err error) bool {
	var providerErr *twentyrest.Error
	if !errors.As(err, &providerErr) {
		return false
	}
	switch providerErr.Category {
	case twentyrest.CategoryRateLimited,
		twentyrest.CategoryValidation,
		twentyrest.CategoryUnauthorized,
		twentyrest.CategoryForbidden,
		twentyrest.CategoryInvalid:
		return true
	default:
		return false
	}
}

func (e *OperationEngine) markUnknown(ctx context.Context, op *models.TwentyOperation, cause error) (*OperationResult, error) {
	code := "provider_unknown"
	if cause != nil {
		code = "provider_" + safeErrorCode(cause)
	}
	_, _ = e.Store.AdvanceTwentyOperation(ctx, op.OrganizationID, op.ID, op.Generation, op.ConfigurationRev,
		op.State, models.TwentyOperationDispatchedUnknown, nil, "dispatch_unknown", code)
	op.LastErrorCode = code
	return operationResult(op), fmt.Errorf("%w: %s", ErrOperationNeedsReview, code)
}

// Reconcile resolves dispatched-unknown using the reserved provider identity.
// It never invokes Create, so an absent match is surfaced for review rather
// than risking a duplicate remote record.
func (e *OperationEngine) Reconcile(ctx context.Context, op *models.TwentyOperation, provider OperationProvider) (*OperationResult, error) {
	if op == nil || provider == nil {
		return nil, errors.New("Twenty operation and provider are required")
	}
	if op.State != models.TwentyOperationDispatchedUnknown {
		return operationResult(op), ErrOperationState
	}
	if op.ID == uuid.Nil {
		return operationResult(op), ErrOperationNeedsReview
	}
	claimToken := uuid.New()
	claimed, cerr := e.Store.ClaimTwentyOperation(ctx, op.ID, claimToken, 45*time.Second)
	if cerr != nil {
		return nil, cerr
	}
	if !claimed {
		return operationResult(op), ErrOperationNeedsReview
	}
	defer func() {
		rctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = e.Store.ReleaseTwentyOperationClaim(rctx, op.ID, claimToken)
	}()
	remoteID, found, err := provider.FindByOperation(ctx, op.ObjectKind, op.ID)
	if err != nil {
		return operationResult(op), err
	}
	if !found || remoteID == uuid.Nil {
		ok, advanceErr := e.Store.AdvanceTwentyOperation(ctx, op.OrganizationID, op.ID, op.Generation, op.ConfigurationRev,
			op.State, models.TwentyOperationNeedsReview, nil, "reconcile", "remote_not_identified")
		if advanceErr != nil {
			return nil, advanceErr
		}
		if !ok {
			return nil, ErrOperationFenced
		}
		op.State = models.TwentyOperationNeedsReview
		op.Phase = "reconcile"
		op.LastErrorCode = "remote_not_identified"
		return operationResult(op), ErrOperationNeedsReview
	}
	return e.Identify(ctx, op, remoteID)
}

// Identify persists the provider identity, then marks the operation complete.
func (e *OperationEngine) Identify(ctx context.Context, op *models.TwentyOperation, remoteID uuid.UUID) (*OperationResult, error) {
	if remoteID == uuid.Nil {
		return nil, errors.New("Twenty remote id is required")
	}
	ok, err := e.Store.AdvanceTwentyOperation(ctx, op.OrganizationID, op.ID, op.Generation, op.ConfigurationRev,
		op.State, models.TwentyOperationRemoteIdentified, &remoteID, "identified", "")
	if err != nil {
		return nil, err
	}
	if !ok {
		return nil, ErrOperationFenced
	}
	op.State = models.TwentyOperationRemoteIdentified
	op.ExternalID = &remoteID
	op.Phase = "identified"
	ok, err = e.Store.AdvanceTwentyOperation(ctx, op.OrganizationID, op.ID, op.Generation, op.ConfigurationRev,
		op.State, models.TwentyOperationCompleted, &remoteID, "completed", "")
	if err != nil {
		return nil, err
	}
	if !ok {
		return nil, ErrOperationFenced
	}
	op.State = models.TwentyOperationCompleted
	op.Phase = "completed"
	return operationResult(op), nil
}

func operationResult(op *models.TwentyOperation) *OperationResult {
	return &OperationResult{ID: op.ID, State: op.State, RemoteID: op.ExternalID}
}

func safeErrorCode(err error) string {
	if err == nil {
		return "unknown"
	}
	for _, r := range err.Error() {
		if (r < 'a' || r > 'z') && (r < 'A' || r > 'Z') && (r < '0' || r > '9') && r != '_' {
			return "error"
		}
	}
	return err.Error()
}
