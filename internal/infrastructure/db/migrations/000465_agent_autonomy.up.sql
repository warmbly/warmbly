CREATE TABLE agent_autonomy (
    org_id uuid PRIMARY KEY REFERENCES organizations(id) ON DELETE CASCADE,
    revision bigint NOT NULL DEFAULT 1,
    policy jsonb NOT NULL CHECK (policy->>'mode' IN ('legacy','assistant','autonomous','custom')),
    updated_by uuid REFERENCES users(id) ON DELETE SET NULL,
    updated_at timestamptz NOT NULL DEFAULT now()
);

-- Keep a receipt, never arguments, recipients, tokens or tool outputs.
CREATE TABLE agent_operations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    org_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    actor_id uuid NOT NULL,
    agent text NOT NULL,
    tool text NOT NULL,
    request_key uuid NOT NULL,
    fingerprint bytea NOT NULL,
    state text NOT NULL CHECK (state IN ('started','completed','failed','unknown')),
    reserved_micros bigint NOT NULL DEFAULT 0 CHECK (reserved_micros >= 0),
    created_at timestamptz NOT NULL DEFAULT now(),
    finished_at timestamptz,
    UNIQUE (org_id,actor_id,agent,request_key)
);
CREATE INDEX agent_operations_recent ON agent_operations (org_id,created_at DESC,id DESC);
