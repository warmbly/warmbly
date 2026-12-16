-- A public PKCE client. The row grants no workspace access until a member consents.
INSERT INTO oauth_applications (
    id, name, description, website_url, client_id, redirect_uris, allowed_webhook_domains, scopes, is_public
) VALUES (
    '0a4d027d-145d-4f58-9fdc-cfe369c0e379', 'GraphKit',
    'Connect campaigns and contacts and sync replies, bounces and unsubscribes with GraphKit.',
    'https://graphkit.com', 'wmcid_graphkit',
    ARRAY['https://api.graphkit.com/email-oauth/warmbly/callback'], ARRAY['api.graphkit.com'],
    -- Read/write campaigns, read/write contacts, bulk contacts and webhooks.
    (1 << 1) | (1 << 6) | (1 << 2) | (1 << 7) | (1 << 9) | (1 << 12), true
);

-- A connection's own endpoint has a different lifetime from the one managed by the app for the whole workspace.
ALTER TABLE webhook_endpoints ADD COLUMN oauth_grant_id uuid REFERENCES oauth_access_grants (id) ON DELETE CASCADE;
-- Keep the destination and event set fixed for connection callbacks across rolling releases.
ALTER TABLE webhook_endpoints ADD CONSTRAINT webhook_connection_callback CHECK (
    oauth_grant_id IS NULL OR (
        oauth_application_id IS NULL
        AND url ~ '^https://api[.]graphkit[.]com/webhooks/email/[0-9a-f-]{36}[?]token=[A-Za-z0-9_-]+$'
        AND cardinality(event_types) > 0
        AND event_types <@ ARRAY['campaign.reply_received', 'campaign.email_bounced', 'campaign.unsubscribed']::text[]
    )
) NOT VALID;
CREATE UNIQUE INDEX webhook_endpoints_by_grant ON webhook_endpoints (oauth_grant_id) WHERE oauth_grant_id IS NOT NULL;

CREATE FUNCTION retire_oauth_grant_endpoints() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM webhook_endpoints WHERE oauth_grant_id = NEW.id AND organization_id = NEW.organization_id;
    RETURN NEW;
END;
$$;

CREATE TRIGGER retire_oauth_grant_endpoints AFTER UPDATE OF revoked_at ON oauth_access_grants
    FOR EACH ROW WHEN (OLD.revoked_at IS NULL AND NEW.revoked_at IS NOT NULL)
    EXECUTE FUNCTION retire_oauth_grant_endpoints();
