package repository

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"github.com/warmbly/warmbly/internal/models"
)

var (
	ErrAgentPolicyChanged = errors.New("agent settings changed, refresh and try again")
	ErrAgentBudget        = errors.New("this action exceeds the workspace's remaining monthly agent budget")
	ErrAgentKeyReuse      = errors.New("request_id already used with a different tool or arguments")
)

type AgentAutonomyRepository struct{ db *db.DB }

func NewAgentAutonomyRepository(database *db.DB) *AgentAutonomyRepository {
	return &AgentAutonomyRepository{database}
}

func (r *AgentAutonomyRepository) Policy(ctx context.Context, org uuid.UUID) (models.AgentPolicy, error) {
	var p models.AgentPolicy
	var rev int64
	err := r.db.QueryRow(ctx, "SELECT policy, revision FROM agent_autonomy WHERE org_id=$1", org).Scan(&p, &rev)
	if errors.Is(err, pgx.ErrNoRows) {
		return models.AgentPolicy{Mode: "legacy"}, nil
	}
	p.Revision = rev
	return p, err
}

func (r *AgentAutonomyRepository) Allowed(ctx context.Context, org uuid.UUID, agent, action string) bool {
	p, err := r.Policy(ctx, org)
	return err == nil && p.Allows(agent, action)
}

func (r *AgentAutonomyRepository) Save(ctx context.Context, org, actor uuid.UUID, p models.AgentPolicy) (models.AgentPolicy, error) {
	if err := p.Validate(); err != nil {
		return p, err
	}
	data, err := json.Marshal(p)
	if err != nil {
		return p, err
	}
	if p.Revision == 0 {
		err = r.db.QueryRow(ctx, `INSERT INTO agent_autonomy (org_id,policy,updated_by) VALUES ($1,$2,$3)
    ON CONFLICT DO NOTHING RETURNING revision`, org, data, actor).Scan(&p.Revision)
	} else {
		err = r.db.QueryRow(ctx, `UPDATE agent_autonomy SET policy=$2,updated_by=$3,revision=revision+1,updated_at=now()
    WHERE org_id=$1 AND revision=$4 RETURNING revision`, org, data, actor, p.Revision).Scan(&p.Revision)
	}
	if errors.Is(err, pgx.ErrNoRows) {
		return p, ErrAgentPolicyChanged
	}
	return p, err
}

func (r *AgentAutonomyRepository) Identities(ctx context.Context, org uuid.UUID) ([]models.AgentIdentity, error) {
	rows, err := r.db.Query(ctx, `SELECT 'key:'||id::text AS id, 'API key · '||name AS label FROM api_keys
    WHERE organization_id=$1 AND status='active' AND (expires_at IS NULL OR expires_at>now())
    UNION ALL SELECT 'oauth:'||g.id::text, 'OAuth · '||a.name||' · '||left(g.id::text,8)
    FROM oauth_access_grants g JOIN oauth_applications a ON a.id=g.application_id
    WHERE g.organization_id=$1 AND `+grantIsLiveAs+` ORDER BY label,id`, org)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowToStructByPos[models.AgentIdentity])
}

const agentReceiptColumns = `id, request_key, agent, tool, state, reserved_micros, created_at, finished_at`
const agentBudgetQuery = `SELECT coalesce(sum(reserved_micros),0)::bigint FROM agent_operations
 WHERE org_id=$1 AND created_at>=date_trunc('month',now(),'UTC')`

func (r *AgentAutonomyRepository) MonthReserved(ctx context.Context, org uuid.UUID) (int64, error) {
	var sum int64
	err := r.db.QueryRow(ctx, agentBudgetQuery, org).Scan(&sum)
	return sum, err
}

func (r *AgentAutonomyRepository) Recent(ctx context.Context, org uuid.UUID) ([]models.AgentOperation, error) {
	rows, err := r.db.Query(ctx, "SELECT "+agentReceiptColumns+" FROM agent_operations WHERE org_id=$1 ORDER BY created_at DESC,id DESC LIMIT 25", org)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (models.AgentOperation, error) { return readAgentReceipt(row) })
}

func (r *AgentAutonomyRepository) Status(ctx context.Context, org, actor uuid.UUID, agent string, key uuid.UUID) (models.AgentOperation, error) {
	return readAgentReceipt(r.db.QueryRow(ctx, "SELECT "+agentReceiptColumns+" FROM agent_operations WHERE org_id=$1 AND actor_id=$2 AND agent=$3 AND request_key=$4", org, actor, agent, key))
}

func readAgentReceipt(row pgx.Row) (models.AgentOperation, error) {
	var o models.AgentOperation
	err := row.Scan(&o.ID, &o.RequestKey, &o.Agent, &o.Tool, &o.State, &o.Reserved, &o.CreatedAt, &o.FinishedAt)
	if o.State == "started" && time.Since(o.CreatedAt) > 15*time.Minute {
		o.State = "unknown"
	}
	return o, err
}

type AgentRequest struct {
	Org, Actor, Key uuid.UUID
	Agent, Tool     string
	Fingerprint     []byte
	Reserved        int64
	Revision        int64
}

// Claim and reserve in a short transaction. No provider call holds a database lock.
func (r *AgentAutonomyRepository) Claim(ctx context.Context, in AgentRequest) (models.AgentOperation, bool, error) {
	var o models.AgentOperation
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return o, false, err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	var policy models.AgentPolicy
	var revision int64
	err = tx.QueryRow(ctx, "SELECT policy,revision FROM agent_autonomy WHERE org_id=$1 FOR UPDATE", in.Org).Scan(&policy, &revision)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return o, false, err
	}
	if revision != in.Revision || policy.Paused {
		return o, false, ErrAgentPolicyChanged
	}
	o, err = readAgentReceipt(tx.QueryRow(ctx, `INSERT INTO agent_operations(org_id,actor_id,agent,tool,request_key,fingerprint,state,reserved_micros)
   VALUES($1,$2,$3,$4,$5,$6,'started',$7) ON CONFLICT DO NOTHING RETURNING `+agentReceiptColumns,
		in.Org, in.Actor, in.Agent, in.Tool, in.Key, in.Fingerprint, in.Reserved))
	if errors.Is(err, pgx.ErrNoRows) {
		var fp []byte
		err = tx.QueryRow(ctx, "SELECT fingerprint FROM agent_operations WHERE org_id=$1 AND actor_id=$2 AND agent=$3 AND request_key=$4", in.Org, in.Actor, in.Agent, in.Key).Scan(&fp)
		if err != nil {
			return o, false, err
		}
		if !bytes.Equal(fp, in.Fingerprint) {
			return o, false, ErrAgentKeyReuse
		}
		o, err = readAgentReceipt(tx.QueryRow(ctx, "SELECT "+agentReceiptColumns+" FROM agent_operations WHERE org_id=$1 AND actor_id=$2 AND agent=$3 AND request_key=$4", in.Org, in.Actor, in.Agent, in.Key))
		return o, false, err
	}
	if err != nil {
		return o, false, err
	}
	if in.Reserved > policy.MonthlyMicros {
		return o, false, ErrAgentBudget
	}
	if in.Reserved > 0 {
		var total int64
		if err = tx.QueryRow(ctx, agentBudgetQuery, in.Org).Scan(&total); err != nil {
			return o, false, err
		}
		if total > policy.MonthlyMicros {
			return o, false, ErrAgentBudget
		}
	}
	return o, true, tx.Commit(ctx)
}

func (r *AgentAutonomyRepository) Finish(ctx context.Context, org, id uuid.UUID, state string) error {
	_, err := r.db.Exec(ctx, "UPDATE agent_operations SET state=$3,finished_at=now() WHERE org_id=$1 AND id=$2 AND state='started'", org, id, state)
	return err
}
