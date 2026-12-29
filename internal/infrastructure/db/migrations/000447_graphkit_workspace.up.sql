-- A workspace grant belongs to one Warmbly instance and one GraphKit workspace.
ALTER TABLE oauth_applications DROP CONSTRAINT oauth_applications_status_check,
    ADD CONSTRAINT oauth_applications_status_check CHECK (
        status IN ('active', 'disabled') OR
        (status IN ('issuer_bound', 'workspace_bound') AND is_public AND organization_id IS NULL AND created_by IS NULL)
    ) NOT VALID;

INSERT INTO oauth_applications (
    id, name, description, website_url, client_id, redirect_uris, allowed_webhook_domains, scopes, is_public, status
) VALUES (
    '19ff72d9-a1c9-46e1-bd42-d7f5301e1a1e', 'GraphKit Workspace',
    'Connect both workspaces for social accounts, mailboxes, campaign sync and AI tools. Authorized agents can make changes directly.',
    'https://graphkit.com', 'wmcid_graphkit_workspace',
    ARRAY['https://api.graphkit.com/email-oauth/warmbly/callback'], ARRAY['api.graphkit.com'],
    134268049407, true, 'workspace_bound'
);

CREATE TABLE graphkit_workspace_connections (
    organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    kind text NOT NULL DEFAULT 'workspace' CHECK (kind IN ('workspace', 'social')),
    PRIMARY KEY (organization_id, kind),
    -- Keep the account credential until GraphKit has acknowledged revocation.
    grant_id uuid UNIQUE REFERENCES oauth_access_grants(id) ON DELETE SET NULL,
    social_user_id uuid REFERENCES users(id) ON DELETE SET NULL,
    workspace_id uuid NOT NULL,
    connection_id uuid NOT NULL UNIQUE,
    workspace_name text NOT NULL,
    account_token_encrypted bytea NOT NULL,
    agent_token_encrypted bytea,
    social_enabled boolean NOT NULL,
    mailboxes_enabled boolean NOT NULL,
    events_cursor text NOT NULL DEFAULT '',
    accounts_synced_at timestamptz,
    updated_at timestamptz NOT NULL DEFAULT now(),
    CHECK ((kind='workspace' AND agent_token_encrypted IS NOT NULL AND social_user_id IS NULL) OR
           (kind='social' AND grant_id IS NULL AND agent_token_encrypted IS NULL AND social_enabled AND NOT mailboxes_enabled))
);

CREATE UNIQUE INDEX graphkit_one_social_connection ON graphkit_workspace_connections(organization_id) WHERE social_enabled;
