package repository

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/warmbly/warmbly/internal/models"
)

// TwentyCheckpointMirror applies mirror writes using the transaction held by
// the checkpoint repository. Callers must not perform network work here.
type TwentyCheckpointMirror func(context.Context, pgx.Tx) error

// TwentyRepository owns target identity and instance-local state that cannot be
// safely represented by the provider-neutral CRM mirror tables.
type TwentyRepository interface {
	GetTwentyTarget(ctx context.Context, orgID uuid.UUID) (*models.TwentyTargetBinding, error)
	PutTwentyTarget(ctx context.Context, target *models.TwentyTargetBinding) error
	ActivateTwentyTarget(ctx context.Context, orgID, connectionID uuid.UUID, workspaceID, origin string) (*models.TwentyTargetBinding, error)
	BlockTwentyTarget(ctx context.Context, orgID uuid.UUID, generation int64) error
	ListTwentyFieldBindings(ctx context.Context, orgID uuid.UUID) ([]models.TwentyFieldBinding, error)
	UpsertTwentyFieldBinding(ctx context.Context, binding *models.TwentyFieldBinding) error
	DeleteTwentyFieldBinding(ctx context.Context, orgID, bindingID uuid.UUID, revision int64) error
	PrepareTwentyOperation(ctx context.Context, orgID uuid.UUID, generation, configurationRevision int64, objectKind string, localOperationID uuid.UUID) (*models.TwentyOperation, error)
	AdvanceTwentyOperation(ctx context.Context, orgID, operationID uuid.UUID, generation, configurationRevision int64, from, to models.TwentyOperationState, externalID *uuid.UUID, phase, errorCode string) (bool, error)
	ClaimTwentyOperation(ctx context.Context, operationID, claimToken uuid.UUID, lease time.Duration) (bool, error)
	GetTwentyCheckpoint(ctx context.Context, orgID uuid.UUID, generation int64, objectKind string) (*models.TwentyPullCheckpoint, error)
	ClaimTwentyCheckpoint(ctx context.Context, checkpoint *models.TwentyPullCheckpoint, lease time.Duration) (uuid.UUID, bool, error)
	SaveTwentyCheckpoint(ctx context.Context, checkpoint *models.TwentyPullCheckpoint, leaseToken uuid.UUID) (bool, error)
	WithTwentyCheckpoint(ctx context.Context, checkpoint *models.TwentyPullCheckpoint, leaseToken uuid.UUID, mirror TwentyCheckpointMirror) (bool, error)
	UpsertTwentyBaseline(ctx context.Context, baseline *models.TwentyFieldBaseline) error
	ListTwentyBaselines(ctx context.Context, orgID uuid.UUID, generation int64, bindingID, localRecordID uuid.UUID) ([]models.TwentyFieldBaseline, error)

	// Phase 2 cutover & relation links
	CreateTwentyCutoverRun(ctx context.Context, run *models.TwentyCutoverRun) error
	GetTwentyCutoverRun(ctx context.Context, orgID, runID uuid.UUID) (*models.TwentyCutoverRun, error)
	GetActiveTwentyCutoverRun(ctx context.Context, orgID uuid.UUID) (*models.TwentyCutoverRun, error)
	UpdateTwentyCutoverRunState(ctx context.Context, orgID, runID uuid.UUID, from, to models.TwentyCutoverState, counts map[string]int64, lastErr string) (bool, error)
	UpsertTwentyStageRow(ctx context.Context, row *models.TwentyCutoverStageRow) error
	ListTwentyStageRows(ctx context.Context, orgID, runID uuid.UUID, objectKind string, limit int) ([]models.TwentyCutoverStageRow, error)
	UpsertTwentyRelationLink(ctx context.Context, link *models.TwentyRelationLink) error
	UpsertTwentyRelationLinkTx(ctx context.Context, tx pgx.Tx, link *models.TwentyRelationLink) error
	ArchiveTwentyRelationLink(ctx context.Context, orgID uuid.UUID, generation int64, kind string, edgeRemoteID uuid.UUID) error
	ArchiveTwentyRelationLinkTx(ctx context.Context, tx pgx.Tx, orgID uuid.UUID, generation int64, kind string, edgeRemoteID uuid.UUID) error
	TwentyRelationParentByEdge(ctx context.Context, orgID uuid.UUID, generation int64, kind string, edgeRemoteID uuid.UUID) (uuid.UUID, error)
	ListTwentyRelationLinks(ctx context.Context, orgID uuid.UUID, generation int64, kind string, parentRemoteID uuid.UUID) ([]models.TwentyRelationLink, error)
}

// GetTwentyTarget returns the pinned target, not a target inferred from a
// connection hostname.
func (r *crmProviderRepository) GetTwentyTarget(ctx context.Context, orgID uuid.UUID) (*models.TwentyTargetBinding, error) {
	var target models.TwentyTargetBinding
	err := r.db.QueryRow(ctx, `
		SELECT organization_id, connection_id, origin, workspace_identity, generation,
			configuration_revision, COALESCE(schema_fingerprint, ''), state, created_at, updated_at
		FROM twenty_target_bindings WHERE organization_id = $1`, orgID).
		Scan(&target.OrganizationID, &target.ConnectionID, &target.Origin, &target.WorkspaceID,
			&target.Generation, &target.ConfigurationRevision, &target.SchemaFingerprint, &target.State, &target.CreatedAt, &target.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &target, nil
}

func (r *crmProviderRepository) PutTwentyTarget(ctx context.Context, target *models.TwentyTargetBinding) error {
	if target == nil || target.OrganizationID == uuid.Nil || target.Generation <= 0 ||
		target.WorkspaceID == "" || target.Origin == "" {
		return errors.New("invalid Twenty target")
	}
	_, err := r.db.Exec(ctx, `
		INSERT INTO twenty_target_bindings
			(organization_id, connection_id, origin, workspace_identity, generation, configuration_revision, schema_fingerprint, state, created_at, updated_at)
		VALUES ($1, $2, $3, $4, $5, COALESCE(NULLIF($6, 0), 1), NULLIF($7, ''), $8, COALESCE($9, NOW()), NOW())
		ON CONFLICT (organization_id) DO UPDATE SET
			connection_id = EXCLUDED.connection_id, configuration_revision = EXCLUDED.configuration_revision,
			schema_fingerprint = EXCLUDED.schema_fingerprint, state = EXCLUDED.state, updated_at = NOW()
		
		WHERE twenty_target_bindings.workspace_identity = EXCLUDED.workspace_identity
		  AND twenty_target_bindings.origin = EXCLUDED.origin
		  AND twenty_target_bindings.generation = EXCLUDED.generation`,
		target.OrganizationID, target.ConnectionID, target.Origin, target.WorkspaceID,
		target.Generation, target.ConfigurationRevision, target.SchemaFingerprint, target.State, nullableTime(target.CreatedAt))
	return err
}

// ActivateTwentyTarget is the only operation that changes target generation.
// A different workspace identity is refused by the immutable-target contract.
func (r *crmProviderRepository) ActivateTwentyTarget(ctx context.Context, orgID, connectionID uuid.UUID, workspaceID, origin string) (*models.TwentyTargetBinding, error) {
	if orgID == uuid.Nil || connectionID == uuid.Nil || workspaceID == "" || origin == "" {
		return nil, errors.New("incomplete Twenty target")
	}
	var target models.TwentyTargetBinding
	err := r.db.QueryRow(ctx, `
		INSERT INTO twenty_target_bindings
			(organization_id, connection_id, origin, workspace_identity, generation, state)
		VALUES ($1, $2, $3, $4, 1, 'active')
		ON CONFLICT (organization_id) DO UPDATE SET
			connection_id = EXCLUDED.connection_id,
			generation = twenty_target_bindings.generation + 1,
			state = 'active', updated_at = NOW()
		WHERE twenty_target_bindings.workspace_identity = EXCLUDED.workspace_identity
		  AND twenty_target_bindings.origin = EXCLUDED.origin
		RETURNING organization_id, connection_id, origin, workspace_identity, generation, state, created_at, updated_at`,
		orgID, connectionID, origin, workspaceID).Scan(&target.OrganizationID, &target.ConnectionID,
		&target.Origin, &target.WorkspaceID, &target.Generation, &target.State, &target.CreatedAt, &target.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errors.New("Twenty target identity cannot change")
	}
	if err != nil {
		return nil, err
	}
	return &target, nil
}

func (r *crmProviderRepository) BlockTwentyTarget(ctx context.Context, orgID uuid.UUID, generation int64) error {
	_, err := r.db.Exec(ctx, `UPDATE twenty_target_bindings SET state = 'blocked', updated_at = NOW()
		WHERE organization_id = $1 AND generation = $2`, orgID, generation)
	return err
}

func (r *crmProviderRepository) ListTwentyFieldBindings(ctx context.Context, orgID uuid.UUID) ([]models.TwentyFieldBinding, error) {
	rows, err := r.db.Query(ctx, `SELECT id, organization_id, provider_object_id, provider_field_id,
		local_entity, local_field, provider_type, direction, clear_policy, state, revision, label, api_name, leaf_config, created_at, updated_at
		FROM twenty_field_bindings WHERE organization_id = $1 ORDER BY local_entity, local_field`, orgID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []models.TwentyFieldBinding
	for rows.Next() {
		var b models.TwentyFieldBinding
		if err := rows.Scan(&b.ID, &b.OrganizationID, &b.ProviderObjectID, &b.ProviderFieldID,
			&b.LocalEntity, &b.LocalField, &b.ProviderType, &b.Direction, &b.ClearPolicy,
			&b.State, &b.Revision, &b.Label, &b.APIName, &b.LeafConfig, &b.CreatedAt, &b.UpdatedAt); err != nil {
			return nil, err
		}
		out = append(out, b)
	}
	return out, rows.Err()
}

func (r *crmProviderRepository) UpsertTwentyFieldBinding(ctx context.Context, b *models.TwentyFieldBinding) error {
	if b == nil || b.OrganizationID == uuid.Nil || b.ProviderObjectID == uuid.Nil || b.ProviderFieldID == uuid.Nil || b.LocalField == "" {
		return errors.New("invalid Twenty field binding")
	}
	_, err := r.db.Exec(ctx, `
		INSERT INTO twenty_field_bindings
			(id, organization_id, provider_object_id, provider_field_id, local_entity, local_field, provider_type,
			 direction, clear_policy, state, revision, label, api_name, leaf_config, created_at, updated_at)
		VALUES (COALESCE(NULLIF($1, '00000000-0000-0000-0000-000000000000'), gen_random_uuid()), $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, NULLIF($14, ''), NOW(), NOW())
		ON CONFLICT (organization_id, local_entity, local_field) DO UPDATE SET
			provider_object_id = EXCLUDED.provider_object_id, provider_field_id = EXCLUDED.provider_field_id,
			provider_type = EXCLUDED.provider_type, direction = EXCLUDED.direction, clear_policy = EXCLUDED.clear_policy,
			state = EXCLUDED.state, revision = twenty_field_bindings.revision + 1,
			label = EXCLUDED.label, api_name = EXCLUDED.api_name, updated_at = NOW()
		WHERE twenty_field_bindings.revision = $11`,
		b.ID, b.OrganizationID, b.ProviderObjectID, b.ProviderFieldID, b.LocalEntity, b.LocalField,
		b.ProviderType, b.Direction, b.ClearPolicy, b.State, b.Revision, b.Label, b.APIName, string(b.LeafConfig))
	return err
}

func (r *crmProviderRepository) DeleteTwentyFieldBinding(ctx context.Context, orgID, bindingID uuid.UUID, revision int64) error {
	_, err := r.db.Exec(ctx, `DELETE FROM twenty_field_bindings WHERE organization_id = $1 AND id = $2 AND revision = $3`, orgID, bindingID, revision)
	return err
}

func (r *crmProviderRepository) PrepareTwentyOperation(ctx context.Context, orgID uuid.UUID, generation, configurationRevision int64, objectKind string, localOperationID uuid.UUID) (*models.TwentyOperation, error) {
	if orgID == uuid.Nil || generation <= 0 || configurationRevision <= 0 || localOperationID == uuid.Nil || objectKind == "" {
		return nil, errors.New("invalid Twenty operation")
	}
	var op models.TwentyOperation
	err := r.db.QueryRow(ctx, `
		INSERT INTO twenty_operation_ledger (organization_id, generation, configuration_revision, object_kind, local_operation_id, state)
		VALUES ($1, $2, $3, $4, $5, 'prepared')
		ON CONFLICT (organization_id, generation, object_kind, local_operation_id)
		DO UPDATE SET updated_at = NOW()
		RETURNING id, organization_id, generation, configuration_revision, object_kind, local_operation_id, state,
			external_id, phase, last_error_code, created_at, updated_at`, orgID, generation, configurationRevision, objectKind, localOperationID).
		Scan(&op.ID, &op.OrganizationID, &op.Generation, &op.ConfigurationRev, &op.ObjectKind, &op.LocalOperationID,
			&op.State, &op.ExternalID, &op.Phase, &op.LastErrorCode, &op.CreatedAt, &op.UpdatedAt)
	return &op, err
}

func (r *crmProviderRepository) AdvanceTwentyOperation(ctx context.Context, orgID, operationID uuid.UUID, generation, configurationRevision int64, from, to models.TwentyOperationState, externalID *uuid.UUID, phase, errorCode string) (bool, error) {
	tag, err := r.db.Exec(ctx, `UPDATE twenty_operation_ledger SET state = $5, external_id = COALESCE($6, external_id),
		phase = $7, last_error_code = $8, updated_at = NOW()
		WHERE organization_id = $1 AND id = $2 AND generation = $3 AND configuration_revision = $4 AND state = $9`,
		orgID, operationID, generation, configurationRevision, to, externalID, phase, errorCode, from)
	return tag.RowsAffected() == 1, err
}

func (r *crmProviderRepository) ClaimTwentyOperation(ctx context.Context, operationID, claimToken uuid.UUID, lease time.Duration) (bool, error) {
	if operationID == uuid.Nil || claimToken == uuid.Nil || lease <= 0 {
		return false, errors.New("invalid Twenty operation claim")
	}
	tag, err := r.db.Exec(ctx, `UPDATE twenty_operation_ledger
		SET claim_token = $2, claim_expires_at = NOW() + make_interval(secs => $3), updated_at = NOW()
		WHERE id = $1 AND (claim_token IS NULL OR claim_expires_at IS NULL OR claim_expires_at <= NOW())`, operationID, claimToken, lease.Seconds())
	return tag.RowsAffected() == 1, err
}

func (r *crmProviderRepository) GetTwentyCheckpoint(ctx context.Context, orgID uuid.UUID, generation int64, objectKind string) (*models.TwentyPullCheckpoint, error) {
	var c models.TwentyPullCheckpoint
	err := r.db.QueryRow(ctx, `SELECT organization_id, generation, object_kind, query_revision, window_lower, window_upper,
		COALESCE(next_cursor, ''), completed_through, last_updated_at, last_record_id, restart_count, lease_token, lease_until, updated_at
		FROM twenty_pull_checkpoints WHERE organization_id = $1 AND generation = $2 AND object_kind = $3`, orgID, generation, objectKind).
		Scan(&c.OrganizationID, &c.Generation, &c.ObjectKind, &c.QueryRevision, &c.WindowLower, &c.WindowUpper,
			&c.NextCursor, &c.CompletedThrough, &c.LastUpdatedAt, &c.LastRecordID, &c.RestartCount, &c.LeaseToken, &c.LeaseUntil, &c.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &c, nil
}

func (r *crmProviderRepository) ClaimTwentyCheckpoint(ctx context.Context, c *models.TwentyPullCheckpoint, lease time.Duration) (uuid.UUID, bool, error) {
	if c == nil || c.OrganizationID == uuid.Nil || c.Generation <= 0 || c.ObjectKind == "" || lease <= 0 {
		return uuid.Nil, false, errors.New("invalid Twenty checkpoint lease")
	}
	token := uuid.New()
	var claimed uuid.UUID
	err := r.db.QueryRow(ctx, `
		INSERT INTO twenty_pull_checkpoints (organization_id, generation, object_kind, next_cursor, lease_token, lease_until)
		VALUES ($1, $2, $3, '', $4, NOW() + make_interval(secs => $5))
		ON CONFLICT (organization_id, generation, object_kind) DO UPDATE SET
			next_cursor = COALESCE(twenty_pull_checkpoints.next_cursor, ''),
			lease_token = EXCLUDED.lease_token, lease_until = EXCLUDED.lease_until, updated_at = NOW()
		WHERE twenty_pull_checkpoints.lease_until IS NULL OR twenty_pull_checkpoints.lease_until <= NOW()
		RETURNING lease_token`, c.OrganizationID, c.Generation, c.ObjectKind, token, lease.Seconds()).Scan(&claimed)
	if errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil, false, nil
	}
	if err != nil {
		return uuid.Nil, false, err
	}
	return claimed, true, nil
}

func (r *crmProviderRepository) SaveTwentyCheckpoint(ctx context.Context, c *models.TwentyPullCheckpoint, leaseToken uuid.UUID) (bool, error) {
	if c == nil || c.OrganizationID == uuid.Nil || c.Generation <= 0 || c.ObjectKind == "" || leaseToken == uuid.Nil {
		return false, errors.New("invalid Twenty checkpoint")
	}
	tag, err := r.db.Exec(ctx, `
		UPDATE twenty_pull_checkpoints SET query_revision = $4, window_lower = $5, window_upper = $6,
			next_cursor = $7, completed_through = $8, last_updated_at = $9, last_record_id = $10,
			restart_count = $11, updated_at = NOW()
		WHERE organization_id = $1 AND generation = $2 AND object_kind = $3
		  AND lease_token = $12 AND lease_until > NOW()`, c.OrganizationID, c.Generation, c.ObjectKind,
		c.QueryRevision, c.WindowLower, c.WindowUpper, c.NextCursor, c.CompletedThrough, c.LastUpdatedAt,
		c.LastRecordID, c.RestartCount, leaseToken)
	return tag.RowsAffected() == 1, err
}

func (r *crmProviderRepository) WithTwentyCheckpoint(ctx context.Context, c *models.TwentyPullCheckpoint, leaseToken uuid.UUID, mirror TwentyCheckpointMirror) (bool, error) {
	if mirror == nil {
		return false, errors.New("Twenty checkpoint mirror callback is required")
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return false, err
	}
	defer tx.Rollback(ctx)
	var activeTarget int
	if err := tx.QueryRow(ctx, `SELECT 1 FROM twenty_target_bindings
		WHERE organization_id = $1 AND generation = $2 AND state = 'active'
		FOR SHARE`, c.OrganizationID, c.Generation).Scan(&activeTarget); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return false, nil
		}
		return false, err
	}
	var valid bool
	if err := tx.QueryRow(ctx, `SELECT lease_until > NOW() FROM twenty_pull_checkpoints
		WHERE organization_id = $1 AND generation = $2 AND object_kind = $3 AND lease_token = $4
		FOR UPDATE`, c.OrganizationID, c.Generation, c.ObjectKind, leaseToken).Scan(&valid); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return false, nil
		}
		return false, err
	}
	if !valid {
		return false, nil
	}
	if err := mirror(ctx, tx); err != nil {
		return false, err
	}
	var updated int64
	if err := tx.QueryRow(ctx, `UPDATE twenty_pull_checkpoints SET query_revision = $4, window_lower = $5, window_upper = $6,
		next_cursor = $7, completed_through = $8, last_updated_at = $9, last_record_id = $10,
		restart_count = $11, updated_at = NOW()
		WHERE organization_id = $1 AND generation = $2 AND object_kind = $3
		  AND lease_token = $12 AND lease_until > NOW() RETURNING 1`, c.OrganizationID, c.Generation, c.ObjectKind,
		c.QueryRevision, c.WindowLower, c.WindowUpper, c.NextCursor, c.CompletedThrough, c.LastUpdatedAt,
		c.LastRecordID, c.RestartCount, leaseToken).Scan(&updated); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return false, nil
		}
		return false, err
	}
	if err := tx.Commit(ctx); err != nil {
		return false, err
	}
	return updated == 1, nil
}

func (r *crmProviderRepository) UpsertTwentyBaseline(ctx context.Context, baseline *models.TwentyFieldBaseline) error {
	if baseline == nil || baseline.OrganizationID == uuid.Nil || baseline.Generation <= 0 || baseline.BindingID == uuid.Nil ||
		baseline.LocalRecordID == uuid.Nil || baseline.LeafKey == "" || baseline.RemoteID == uuid.Nil || baseline.BindingRevision <= 0 {
		return errors.New("invalid Twenty baseline")
	}
	_, err := r.db.Exec(ctx, `
		INSERT INTO twenty_field_baselines
			(organization_id, generation, binding_id, local_record_id, leaf_key, remote_id, binding_revision,
			 present, is_null, normalized_value, conflict, observed_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, COALESCE($12, NOW()))
		ON CONFLICT (organization_id, generation, binding_id, local_record_id, leaf_key) DO UPDATE SET
			remote_id = EXCLUDED.remote_id, binding_revision = EXCLUDED.binding_revision,
			present = EXCLUDED.present, is_null = EXCLUDED.is_null, normalized_value = EXCLUDED.normalized_value,
			conflict = EXCLUDED.conflict, observed_at = EXCLUDED.observed_at`,
		baseline.OrganizationID, baseline.Generation, baseline.BindingID, baseline.LocalRecordID, baseline.LeafKey,
		baseline.RemoteID, baseline.BindingRevision, baseline.Present, baseline.IsNull, baseline.NormalizedValue,
		baseline.Conflict, nullableTime(baseline.ObservedAt))
	return err
}

func (r *crmProviderRepository) ListTwentyBaselines(ctx context.Context, orgID uuid.UUID, generation int64, bindingID, localRecordID uuid.UUID) ([]models.TwentyFieldBaseline, error) {
	rows, err := r.db.Query(ctx, `SELECT organization_id, generation, binding_id, local_record_id, leaf_key,
		remote_id, binding_revision, present, is_null, normalized_value, conflict, observed_at
		FROM twenty_field_baselines WHERE organization_id = $1 AND generation = $2 AND binding_id = $3 AND local_record_id = $4
		ORDER BY leaf_key`, orgID, generation, bindingID, localRecordID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []models.TwentyFieldBaseline
	for rows.Next() {
		var baseline models.TwentyFieldBaseline
		if err := rows.Scan(&baseline.OrganizationID, &baseline.Generation, &baseline.BindingID, &baseline.LocalRecordID,
			&baseline.LeafKey, &baseline.RemoteID, &baseline.BindingRevision, &baseline.Present, &baseline.IsNull,
			&baseline.NormalizedValue, &baseline.Conflict, &baseline.ObservedAt); err != nil {
			return nil, err
		}
		out = append(out, baseline)
	}
	return out, rows.Err()
}

func (r *crmProviderRepository) CreateTwentyCutoverRun(ctx context.Context, run *models.TwentyCutoverRun) error {
	if run == nil || run.OrganizationID == uuid.Nil || run.ConnectionID == uuid.Nil || run.Generation <= 0 || run.ConfigurationRevision <= 0 {
		return errors.New("invalid Twenty cutover run scope")
	}
	if run.ID == uuid.Nil {
		run.ID = uuid.New()
	}
	if run.ReviewToken == uuid.Nil {
		run.ReviewToken = uuid.New()
	}
	if run.State == "" {
		run.State = models.TwentyCutoverStaging
	}
	countsRaw, err := marshalJSON(run.Counts)
	if err != nil {
		return err
	}
	_, err = r.db.Exec(ctx, `
		INSERT INTO twenty_cutover_runs
			(id, organization_id, connection_id, generation, configuration_revision, starting_provider,
			 starting_connection_id, starting_settings_updated_at, state, review_token, window_lower, window_upper, counts, last_error)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, COALESCE($13, '{}'::jsonb), $14)`,
		run.ID, run.OrganizationID, run.ConnectionID, run.Generation, run.ConfigurationRevision, run.StartingProvider,
		run.StartingConnectionID, run.StartingSettingsUpdated, run.State, run.ReviewToken, run.WindowLower, run.WindowUpper, countsRaw, run.LastError)
	return err
}

func (r *crmProviderRepository) GetTwentyCutoverRun(ctx context.Context, orgID, runID uuid.UUID) (*models.TwentyCutoverRun, error) {
	if orgID == uuid.Nil || runID == uuid.Nil {
		return nil, errors.New("organization and run id are required")
	}
	var run models.TwentyCutoverRun
	var countsRaw []byte
	err := r.db.QueryRow(ctx, `
		SELECT id, organization_id, connection_id, generation, configuration_revision, starting_provider,
			starting_connection_id, starting_settings_updated_at, state, review_token, window_lower, window_upper, counts, last_error, created_at, updated_at
		FROM twenty_cutover_runs WHERE organization_id = $1 AND id = $2`, orgID, runID).
		Scan(&run.ID, &run.OrganizationID, &run.ConnectionID, &run.Generation, &run.ConfigurationRevision, &run.StartingProvider,
			&run.StartingConnectionID, &run.StartingSettingsUpdated, &run.State, &run.ReviewToken, &run.WindowLower, &run.WindowUpper, &countsRaw, &run.LastError, &run.CreatedAt, &run.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if len(countsRaw) > 0 {
		_ = unmarshalJSON(countsRaw, &run.Counts)
	}
	return &run, nil
}

func (r *crmProviderRepository) GetActiveTwentyCutoverRun(ctx context.Context, orgID uuid.UUID) (*models.TwentyCutoverRun, error) {
	if orgID == uuid.Nil {
		return nil, errors.New("organization id is required")
	}
	var run models.TwentyCutoverRun
	var countsRaw []byte
	err := r.db.QueryRow(ctx, `
		SELECT id, organization_id, connection_id, generation, configuration_revision, starting_provider,
			starting_connection_id, starting_settings_updated_at, state, review_token, window_lower, window_upper, counts, last_error, created_at, updated_at
		FROM twenty_cutover_runs WHERE organization_id = $1 AND state IN ('staging', 'ready_for_review', 'publishing')
		LIMIT 1`, orgID).
		Scan(&run.ID, &run.OrganizationID, &run.ConnectionID, &run.Generation, &run.ConfigurationRevision, &run.StartingProvider,
			&run.StartingConnectionID, &run.StartingSettingsUpdated, &run.State, &run.ReviewToken, &run.WindowLower, &run.WindowUpper, &countsRaw, &run.LastError, &run.CreatedAt, &run.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if len(countsRaw) > 0 {
		_ = unmarshalJSON(countsRaw, &run.Counts)
	}
	return &run, nil
}

func (r *crmProviderRepository) UpdateTwentyCutoverRunState(ctx context.Context, orgID, runID uuid.UUID, from, to models.TwentyCutoverState, counts map[string]int64, lastErr string) (bool, error) {
	if orgID == uuid.Nil || runID == uuid.Nil {
		return false, errors.New("organization and run id are required")
	}
	countsRaw, err := marshalJSON(counts)
	if err != nil {
		return false, err
	}
	tag, err := r.db.Exec(ctx, `
		UPDATE twenty_cutover_runs
		SET state = $4, counts = COALESCE($5, counts), last_error = $6, updated_at = NOW()
		WHERE organization_id = $1 AND id = $2 AND state = $3`,
		orgID, runID, from, to, countsRaw, lastErr)
	return tag.RowsAffected() == 1, err
}

func (r *crmProviderRepository) UpsertTwentyStageRow(ctx context.Context, row *models.TwentyCutoverStageRow) error {
	if row == nil || row.OrganizationID == uuid.Nil || row.RunID == uuid.Nil || row.ProviderID == uuid.Nil || row.ObjectKind == "" {
		return errors.New("invalid Twenty stage row")
	}
	_, err := r.db.Exec(ctx, `
		INSERT INTO twenty_cutover_stage_rows
			(organization_id, run_id, object_kind, provider_id, provider_updated_at, version_digest, candidate_local_id, projection, outcome)
		VALUES ($1, $2, $3, $4, $5, $6, $7, COALESCE($8, '{}'::jsonb), $9)
		ON CONFLICT (run_id, object_kind, provider_id) DO UPDATE SET
			provider_updated_at = EXCLUDED.provider_updated_at,
			version_digest = EXCLUDED.version_digest,
			candidate_local_id = EXCLUDED.candidate_local_id,
			projection = EXCLUDED.projection,
			outcome = EXCLUDED.outcome`,
		row.OrganizationID, row.RunID, row.ObjectKind, row.ProviderID, row.ProviderUpdatedAt,
		row.VersionDigest, row.CandidateLocalID, row.Projection, row.Outcome)
	return err
}

func (r *crmProviderRepository) ListTwentyStageRows(ctx context.Context, orgID, runID uuid.UUID, objectKind string, limit int) ([]models.TwentyCutoverStageRow, error) {
	if orgID == uuid.Nil || runID == uuid.Nil {
		return nil, errors.New("organization and run id are required")
	}
	if limit <= 0 || limit > 500 {
		limit = 200
	}
	rows, err := r.db.Query(ctx, `
		SELECT organization_id, run_id, object_kind, provider_id, provider_updated_at, version_digest, candidate_local_id, projection, outcome, created_at
		FROM twenty_cutover_stage_rows
		WHERE organization_id = $1 AND run_id = $2 AND ($3 = '' OR object_kind = $3)
		ORDER BY object_kind, provider_id LIMIT $4`, orgID, runID, objectKind, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []models.TwentyCutoverStageRow
	for rows.Next() {
		var row models.TwentyCutoverStageRow
		if err := rows.Scan(&row.OrganizationID, &row.RunID, &row.ObjectKind, &row.ProviderID, &row.ProviderUpdatedAt,
			&row.VersionDigest, &row.CandidateLocalID, &row.Projection, &row.Outcome, &row.CreatedAt); err != nil {
			return nil, err
		}
		out = append(out, row)
	}
	return out, rows.Err()
}

type twentyExecer interface {
	Exec(context.Context, string, ...any) (pgconn.CommandTag, error)
}

func (r *crmProviderRepository) UpsertTwentyRelationLink(ctx context.Context, link *models.TwentyRelationLink) error {
	return r.upsertTwentyRelationLink(ctx, r.db, link)
}

func (r *crmProviderRepository) UpsertTwentyRelationLinkTx(ctx context.Context, tx pgx.Tx, link *models.TwentyRelationLink) error {
	if tx == nil {
		return r.upsertTwentyRelationLink(ctx, r.db, link)
	}
	return r.upsertTwentyRelationLink(ctx, tx, link)
}

func (r *crmProviderRepository) upsertTwentyRelationLink(ctx context.Context, exec twentyExecer, link *models.TwentyRelationLink) error {
	if link == nil || link.OrganizationID == uuid.Nil || link.Generation <= 0 || link.ParentRemoteID == uuid.Nil || link.TargetRemoteID == uuid.Nil || link.EdgeRemoteID == uuid.Nil {
		return errors.New("invalid Twenty relation link")
	}
	_, err := exec.Exec(ctx, `
		INSERT INTO twenty_relation_links
			(organization_id, generation, kind, parent_remote_id, target_kind, target_remote_id, edge_remote_id, owned, archived_at, version_digest)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)
		ON CONFLICT (organization_id, generation, kind, edge_remote_id) DO UPDATE SET
			parent_remote_id = EXCLUDED.parent_remote_id,
			target_kind = EXCLUDED.target_kind,
			target_remote_id = EXCLUDED.target_remote_id,
			owned = EXCLUDED.owned OR twenty_relation_links.owned,
			archived_at = EXCLUDED.archived_at,
			version_digest = EXCLUDED.version_digest,
			updated_at = NOW()`,
		link.OrganizationID, link.Generation, link.Kind, link.ParentRemoteID, link.TargetKind,
		link.TargetRemoteID, link.EdgeRemoteID, link.Owned, link.ArchivedAt, link.VersionDigest)
	return err
}

func (r *crmProviderRepository) ArchiveTwentyRelationLink(ctx context.Context, orgID uuid.UUID, generation int64, kind string, edgeRemoteID uuid.UUID) error {
	return r.archiveTwentyRelationLink(ctx, r.db, orgID, generation, kind, edgeRemoteID)
}

func (r *crmProviderRepository) ArchiveTwentyRelationLinkTx(ctx context.Context, tx pgx.Tx, orgID uuid.UUID, generation int64, kind string, edgeRemoteID uuid.UUID) error {
	if tx == nil {
		return r.archiveTwentyRelationLink(ctx, r.db, orgID, generation, kind, edgeRemoteID)
	}
	return r.archiveTwentyRelationLink(ctx, tx, orgID, generation, kind, edgeRemoteID)
}

func (r *crmProviderRepository) archiveTwentyRelationLink(ctx context.Context, exec twentyExecer, orgID uuid.UUID, generation int64, kind string, edgeRemoteID uuid.UUID) error {
	if orgID == uuid.Nil || generation <= 0 || edgeRemoteID == uuid.Nil {
		return errors.New("invalid Twenty relation archive scope")
	}
	_, err := exec.Exec(ctx, `
		UPDATE twenty_relation_links SET archived_at = NOW(), updated_at = NOW()
		WHERE organization_id = $1 AND generation = $2 AND kind = $3 AND edge_remote_id = $4 AND archived_at IS NULL`,
		orgID, generation, kind, edgeRemoteID)
	return err
}

func (r *crmProviderRepository) TwentyRelationParentByEdge(ctx context.Context, orgID uuid.UUID, generation int64, kind string, edgeRemoteID uuid.UUID) (uuid.UUID, error) {
	if orgID == uuid.Nil || generation <= 0 || edgeRemoteID == uuid.Nil {
		return uuid.Nil, nil
	}
	var parentID uuid.UUID
	err := r.db.QueryRow(ctx, `
		SELECT parent_remote_id FROM twenty_relation_links
		WHERE organization_id = $1 AND generation = $2 AND kind = $3 AND edge_remote_id = $4`,
		orgID, generation, kind, edgeRemoteID).Scan(&parentID)
	if errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil, nil
	}
	return parentID, err
}

func (r *crmProviderRepository) ListTwentyRelationLinks(ctx context.Context, orgID uuid.UUID, generation int64, kind string, parentRemoteID uuid.UUID) ([]models.TwentyRelationLink, error) {
	if orgID == uuid.Nil || generation <= 0 {
		return nil, errors.New("invalid Twenty relation link scope")
	}
	rows, err := r.db.Query(ctx, `
		SELECT id, organization_id, generation, kind, parent_remote_id, target_kind, target_remote_id, edge_remote_id, owned, archived_at, version_digest, created_at, updated_at
		FROM twenty_relation_links
		WHERE organization_id = $1 AND generation = $2 AND kind = $3 AND parent_remote_id = $4 AND archived_at IS NULL
		ORDER BY created_at`, orgID, generation, kind, parentRemoteID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []models.TwentyRelationLink
	for rows.Next() {
		var link models.TwentyRelationLink
		if err := rows.Scan(&link.ID, &link.OrganizationID, &link.Generation, &link.Kind, &link.ParentRemoteID,
			&link.TargetKind, &link.TargetRemoteID, &link.EdgeRemoteID, &link.Owned, &link.ArchivedAt, &link.VersionDigest, &link.CreatedAt, &link.UpdatedAt); err != nil {
			return nil, err
		}
		out = append(out, link)
	}
	return out, rows.Err()
}

// ActivateTwentyCutoverTx atomically activates the Twenty target, marks the
// cutover run activated, and writes crm_settings in one transaction.
func (r *crmProviderRepository) ActivateTwentyCutoverTx(ctx context.Context, orgID, runID, connectionID uuid.UUID, workspaceID, origin string, settings *CRMSettingsRow) (*models.TwentyTargetBinding, error) {
	if orgID == uuid.Nil || runID == uuid.Nil || connectionID == uuid.Nil || workspaceID == "" || origin == "" || settings == nil {
		return nil, errors.New("incomplete Twenty cutover activation")
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var target models.TwentyTargetBinding
	err = tx.QueryRow(ctx, `
		INSERT INTO twenty_target_bindings
			(organization_id, connection_id, origin, workspace_identity, generation, state)
		VALUES ($1, $2, $3, $4, 1, 'active')
		ON CONFLICT (organization_id) DO UPDATE SET
			connection_id = EXCLUDED.connection_id,
			generation = CASE
				WHEN twenty_target_bindings.connection_id IS DISTINCT FROM EXCLUDED.connection_id
					OR twenty_target_bindings.state = 'blocked'
				THEN twenty_target_bindings.generation + 1
				ELSE twenty_target_bindings.generation
			END,
			state = 'active', updated_at = NOW()
		WHERE twenty_target_bindings.workspace_identity = EXCLUDED.workspace_identity
		  AND twenty_target_bindings.origin = EXCLUDED.origin
		RETURNING organization_id, connection_id, origin, workspace_identity, generation, configuration_revision, COALESCE(schema_fingerprint, ''), state, created_at, updated_at`,
		orgID, connectionID, origin, workspaceID).Scan(&target.OrganizationID, &target.ConnectionID,
		&target.Origin, &target.WorkspaceID, &target.Generation, &target.ConfigurationRevision, &target.SchemaFingerprint, &target.State, &target.CreatedAt, &target.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errors.New("Twenty target identity cannot change")
	}
	if err != nil {
		return nil, err
	}

	tag, err := tx.Exec(ctx, `
		UPDATE twenty_cutover_runs
		SET state = $4, updated_at = NOW()
		WHERE organization_id = $1 AND id = $2 AND state IN ($3, $4)`,
		orgID, runID, models.TwentyCutoverPublishing, models.TwentyCutoverActivated)
	if err != nil {
		return nil, err
	}
	if tag.RowsAffected() != 1 {
		return nil, errors.New("cutover run is not in publishing state")
	}

	if err := upsertSettings(ctx, tx, settings); err != nil {
		return nil, err
	}
	if err := tx.Commit(ctx); err != nil {
		return nil, err
	}
	return &target, nil
}

// SwitchTwentyToNativeTx atomically blocks the Twenty target (if a generation
// is provided) and persists the native crm_settings row in one transaction.
func (r *crmProviderRepository) SwitchTwentyToNativeTx(ctx context.Context, orgID uuid.UUID, generation int64, settings *CRMSettingsRow) error {
	if orgID == uuid.Nil || settings == nil {
		return errors.New("organization and settings are required")
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if generation > 0 {
		if _, err := tx.Exec(ctx, `UPDATE twenty_target_bindings SET state = 'blocked', updated_at = NOW()
			WHERE organization_id = $1 AND generation = $2`, orgID, generation); err != nil {
			return err
		}
	}
	if err := upsertSettings(ctx, tx, settings); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

func nullableTime(t time.Time) *time.Time {
	if t.IsZero() {
		return nil
	}
	return &t
}
