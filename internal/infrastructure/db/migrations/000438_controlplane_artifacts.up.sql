SET LOCAL lock_timeout = '10s';

-- Hosted review artifacts. The capability token is shown once and only its
-- SHA-256 hash is stored; the HTML is sanitized before it is saved.
CREATE TABLE IF NOT EXISTS controlplane_artifacts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    campaign_id uuid REFERENCES campaigns (id) ON DELETE CASCADE,
    token_hash text NOT NULL UNIQUE,
    html text NOT NULL,
    created_by uuid REFERENCES users (id) ON DELETE SET NULL,
    expires_at timestamptz NOT NULL,
    revoked_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS controlplane_artifacts_org
    ON controlplane_artifacts (organization_id, created_at DESC);
