-- Riftweld control plane: per-recipient review, immutable revisions, and
-- approval bound to content. Deliberately separate from Warmbly's campaign
-- sequences so upstream changes do not collide with this module.

CREATE TABLE IF NOT EXISTS controlplane_campaign_settings (
    campaign_id uuid PRIMARY KEY REFERENCES campaigns(id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    enabled boolean NOT NULL DEFAULT false,
    review_scope text NOT NULL DEFAULT 'all_steps',
    require_verification boolean NOT NULL DEFAULT true,
    require_quality boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT controlplane_campaign_settings_scope_check
        CHECK (review_scope IN ('all_steps', 'first_step'))
);

CREATE TABLE IF NOT EXISTS controlplane_drafts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    campaign_id uuid NOT NULL REFERENCES campaigns(id) ON DELETE CASCADE,
    contact_id uuid NOT NULL REFERENCES contacts(id) ON DELETE CASCADE,
    sequence_id uuid REFERENCES sequences(id) ON DELETE SET NULL,
    step_index integer NOT NULL DEFAULT 1,
    source text NOT NULL DEFAULT 'manual',
    source_system text NOT NULL DEFAULT 'controlplane',
    source_external_id text NOT NULL DEFAULT '',
    current_revision_id uuid,
    review_state text NOT NULL DEFAULT 'pending_review',
    quality_state text NOT NULL DEFAULT 'pending',
    verification_state text NOT NULL DEFAULT 'unknown',
    priority integer NOT NULL DEFAULT 3,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT controlplane_drafts_review_state_check
        CHECK (review_state IN ('pending_review', 'approved', 'rejected', 'revision_requested')),
    CONSTRAINT controlplane_drafts_quality_state_check
        CHECK (quality_state IN ('pending', 'passed', 'warned', 'blocked', 'error')),
    CONSTRAINT controlplane_drafts_step_check CHECK (step_index >= 1)
);

CREATE UNIQUE INDEX IF NOT EXISTS controlplane_drafts_ingest_key
    ON controlplane_drafts (organization_id, source_system, source_external_id)
    WHERE source_external_id <> '';

CREATE INDEX IF NOT EXISTS controlplane_drafts_campaign_state
    ON controlplane_drafts (campaign_id, review_state, created_at DESC);

CREATE INDEX IF NOT EXISTS controlplane_drafts_contact_step
    ON controlplane_drafts (campaign_id, contact_id, step_index);

-- One draft per lead step. Materialized drafts always carry the step's id;
-- manual drafts may omit it and are matched by step_index instead.
CREATE UNIQUE INDEX IF NOT EXISTS controlplane_drafts_pair
    ON controlplane_drafts (campaign_id, contact_id, sequence_id)
    WHERE sequence_id IS NOT NULL;

-- One materialized draft per lead and step. Manual/ingest drafts carry no
-- sequence_id and are left unconstrained.
CREATE UNIQUE INDEX IF NOT EXISTS controlplane_drafts_lead_step
    ON controlplane_drafts (campaign_id, contact_id, sequence_id)
    WHERE sequence_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS controlplane_draft_revisions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    draft_id uuid NOT NULL REFERENCES controlplane_drafts(id) ON DELETE CASCADE,
    revision_no integer NOT NULL,
    recipient_email text NOT NULL,
    sender_account_id uuid REFERENCES email_accounts(id) ON DELETE SET NULL,
    from_name text NOT NULL DEFAULT '',
    reply_to text NOT NULL DEFAULT '',
    subject text NOT NULL,
    body_text text NOT NULL,
    body_html text,
    artifact_url text,
    render_context jsonb NOT NULL DEFAULT '{}'::jsonb,
    content_hash text NOT NULL,
    created_by uuid REFERENCES users(id) ON DELETE SET NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT controlplane_revisions_no_check CHECK (revision_no >= 1),
    CONSTRAINT controlplane_revisions_unique UNIQUE (draft_id, revision_no)
);

CREATE INDEX IF NOT EXISTS controlplane_revisions_draft
    ON controlplane_draft_revisions (draft_id, revision_no DESC);

CREATE TABLE IF NOT EXISTS controlplane_approvals (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    draft_id uuid NOT NULL REFERENCES controlplane_drafts(id) ON DELETE CASCADE,
    revision_id uuid NOT NULL REFERENCES controlplane_draft_revisions(id) ON DELETE CASCADE,
    approval_fingerprint text NOT NULL,
    approved_by uuid REFERENCES users(id) ON DELETE SET NULL,
    approved_at timestamptz NOT NULL DEFAULT now(),
    warnings_ack jsonb NOT NULL DEFAULT '[]'::jsonb,
    revoked_at timestamptz,
    revoked_by uuid REFERENCES users(id) ON DELETE SET NULL,
    revoke_reason text NOT NULL DEFAULT ''
);

CREATE UNIQUE INDEX IF NOT EXISTS controlplane_approvals_active
    ON controlplane_approvals (draft_id)
    WHERE revoked_at IS NULL;

CREATE INDEX IF NOT EXISTS controlplane_approvals_revision
    ON controlplane_approvals (revision_id)
    WHERE revoked_at IS NULL;

CREATE TABLE IF NOT EXISTS controlplane_quality_runs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    draft_id uuid NOT NULL REFERENCES controlplane_drafts(id) ON DELETE CASCADE,
    revision_id uuid NOT NULL REFERENCES controlplane_draft_revisions(id) ON DELETE CASCADE,
    quality_state text NOT NULL,
    findings jsonb NOT NULL DEFAULT '[]'::jsonb,
    judge_state text NOT NULL DEFAULT 'skipped',
    judge_findings jsonb NOT NULL DEFAULT '[]'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT controlplane_quality_state_check
        CHECK (quality_state IN ('passed', 'warned', 'blocked', 'error')),
    CONSTRAINT controlplane_judge_state_check
        CHECK (judge_state IN ('skipped', 'passed', 'warned', 'blocked', 'error'))
);

CREATE INDEX IF NOT EXISTS controlplane_quality_revision
    ON controlplane_quality_runs (revision_id, created_at DESC);

CREATE TABLE IF NOT EXISTS controlplane_review_events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    campaign_id uuid REFERENCES campaigns(id) ON DELETE CASCADE,
    draft_id uuid REFERENCES controlplane_drafts(id) ON DELETE CASCADE,
    revision_id uuid REFERENCES controlplane_draft_revisions(id) ON DELETE SET NULL,
    actor_id uuid REFERENCES users(id) ON DELETE SET NULL,
    action text NOT NULL,
    reason text NOT NULL DEFAULT '',
    detail jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS controlplane_review_events_campaign
    ON controlplane_review_events (campaign_id, created_at DESC);

CREATE INDEX IF NOT EXISTS controlplane_review_events_draft
    ON controlplane_review_events (draft_id, created_at DESC);
