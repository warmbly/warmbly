SET LOCAL lock_timeout = '10s';

-- Versioned quality and risk policies. Rows are immutable; a new version is a
-- new row, and the campaign settings pin the version it releases under.
CREATE TABLE IF NOT EXISTS controlplane_policies (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    kind text NOT NULL,
    name text NOT NULL,
    version integer NOT NULL,
    config jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT controlplane_policies_kind_check CHECK (kind IN ('quality', 'risk')),
    CONSTRAINT controlplane_policies_version_check CHECK (version >= 1),
    CONSTRAINT controlplane_policies_unique_version UNIQUE (organization_id, kind, name, version)
);

CREATE INDEX IF NOT EXISTS controlplane_policies_org_kind
    ON controlplane_policies (organization_id, kind, name, version DESC);

ALTER TABLE controlplane_campaign_settings
    ADD COLUMN IF NOT EXISTS quality_policy_id uuid REFERENCES controlplane_policies (id) ON DELETE SET NULL,
    ADD COLUMN IF NOT EXISTS risk_policy_id uuid REFERENCES controlplane_policies (id) ON DELETE SET NULL;
