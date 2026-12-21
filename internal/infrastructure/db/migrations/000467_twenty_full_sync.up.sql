-- Twenty Phase 2 full CRM synchronization expansion.
-- Adds organization-scoped cutover runs, staging rows, and durable relation links.

DO $$
DECLARE
    c record;
BEGIN
    FOR c IN
        SELECT con.conname
        FROM pg_constraint con
        JOIN pg_class rel ON rel.oid = con.conrelid
        JOIN pg_namespace ns ON ns.oid = rel.relnamespace
        WHERE con.contype = 'c'
          AND ns.nspname = current_schema()
          AND rel.relname = 'crm_external_links'
          AND pg_get_constraintdef(con.oid) LIKE '%object_type%'
    LOOP
        EXECUTE format('ALTER TABLE crm_external_links DROP CONSTRAINT %I', c.conname);
    END LOOP;
END $$;

ALTER TABLE crm_external_links
    ADD CONSTRAINT crm_external_links_object_type_check
    CHECK (object_type IN ('contact', 'company', 'deal', 'task', 'note', 'pipeline', 'stage', 'email', 'meeting'));

CREATE TABLE twenty_cutover_runs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    connection_id uuid NOT NULL REFERENCES integration_connections (id) ON DELETE CASCADE,
    generation bigint NOT NULL CHECK (generation > 0),
    configuration_revision bigint NOT NULL CHECK (configuration_revision > 0),
    starting_provider text NOT NULL CHECK (starting_provider IN ('native', 'hubspot', 'pipedrive', 'twenty')),
    starting_connection_id uuid,
    starting_settings_updated_at timestamptz,
    state text NOT NULL CHECK (state IN ('staging', 'ready_for_review', 'publishing', 'activated', 'cancelled', 'failed')),
    review_token uuid NOT NULL DEFAULT gen_random_uuid(),
    window_lower timestamptz,
    window_upper timestamptz,
    counts jsonb NOT NULL DEFAULT '{}'::jsonb,
    last_error text NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT NOW(),
    updated_at timestamptz NOT NULL DEFAULT NOW(),
    UNIQUE (organization_id, id)
);

CREATE UNIQUE INDEX idx_twenty_cutover_active_org
    ON twenty_cutover_runs (organization_id)
    WHERE state IN ('staging', 'ready_for_review', 'publishing');

CREATE TABLE twenty_cutover_stage_rows (
    organization_id uuid NOT NULL,
    run_id uuid NOT NULL,
    object_kind text NOT NULL CHECK (object_kind IN ('members', 'company', 'person', 'opportunity', 'task', 'note', 'task_target', 'note_target')),
    provider_id uuid NOT NULL,
    provider_updated_at timestamptz,
    version_digest text NOT NULL DEFAULT '',
    candidate_local_id uuid,
    projection jsonb NOT NULL DEFAULT '{}'::jsonb,
    outcome text NOT NULL CHECK (outcome IN ('match', 'new_mirror', 'unlinked_person', 'ambiguous', 'missing_dependency', 'blocked_mapping')),
    created_at timestamptz NOT NULL DEFAULT NOW(),
    PRIMARY KEY (run_id, object_kind, provider_id),
    FOREIGN KEY (organization_id, run_id) REFERENCES twenty_cutover_runs (organization_id, id) ON DELETE CASCADE
);

CREATE INDEX idx_twenty_cutover_stage_org_run
    ON twenty_cutover_stage_rows (organization_id, run_id, object_kind);

CREATE TABLE twenty_relation_links (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    generation bigint NOT NULL CHECK (generation > 0),
    kind text NOT NULL CHECK (kind IN ('task_target', 'note_target')),
    parent_remote_id uuid NOT NULL,
    target_kind text NOT NULL CHECK (target_kind IN ('person', 'company', 'opportunity')),
    target_remote_id uuid NOT NULL,
    edge_remote_id uuid NOT NULL,
    owned boolean NOT NULL DEFAULT false,
    archived_at timestamptz,
    version_digest text NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT NOW(),
    updated_at timestamptz NOT NULL DEFAULT NOW()
);

CREATE UNIQUE INDEX idx_twenty_relation_edge_id
    ON twenty_relation_links (organization_id, generation, kind, edge_remote_id);

CREATE UNIQUE INDEX idx_twenty_relation_active_tuple
    ON twenty_relation_links (organization_id, generation, kind, parent_remote_id, target_kind, target_remote_id)
    WHERE archived_at IS NULL;
