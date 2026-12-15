SET LOCAL lock_timeout = '10s';

-- A scoped, expiring exception for a recipient risk verdict. It never
-- overrides suppression or a confirmed invalid address.
CREATE TABLE IF NOT EXISTS controlplane_risk_overrides (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    draft_id uuid NOT NULL REFERENCES controlplane_drafts (id) ON DELETE CASCADE,
    reason text NOT NULL DEFAULT '',
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    expires_at timestamptz NOT NULL,
    revoked_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX IF NOT EXISTS controlplane_risk_overrides_active
    ON controlplane_risk_overrides (draft_id)
    WHERE revoked_at IS NULL;

CREATE INDEX IF NOT EXISTS controlplane_risk_overrides_org
    ON controlplane_risk_overrides (organization_id, draft_id);
