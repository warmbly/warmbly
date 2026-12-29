-- Only servers that support issuer identification accept these public clients and their tokens.
ALTER TABLE oauth_applications DROP CONSTRAINT oauth_applications_status_check,
    ADD CONSTRAINT oauth_applications_status_check CHECK (
        status IN ('active', 'disabled') OR
        (status = 'issuer_bound' AND is_public AND organization_id IS NULL AND created_by IS NULL)
    ) NOT VALID;

-- A public PKCE client. The row grants no workspace access until a member consents.
INSERT INTO oauth_applications (
    id, name, description, website_url, client_id, redirect_uris, allowed_webhook_domains, scopes, is_public, status
) VALUES (
    '0a4d027d-145d-4f58-9fdc-cfe369c0e379', 'GraphKit',
    'Connect campaigns and contacts and sync replies, bounces and unsubscribes with GraphKit.',
    'https://graphkit.com', 'wmcid_graphkit',
    ARRAY['https://api.graphkit.com/email-oauth/warmbly/callback'], ARRAY['api.graphkit.com'],
    -- Read/write campaigns, read/write contacts, bulk contacts and webhooks.
    (1 << 1) | (1 << 6) | (1 << 2) | (1 << 7) | (1 << 9) | (1 << 12), true, 'issuer_bound'
);

-- A connection's own endpoint has a different lifetime from the one managed by the app for the whole workspace.
ALTER TABLE webhook_endpoints
    ADD COLUMN oauth_grant_id uuid REFERENCES oauth_access_grants (id) ON DELETE CASCADE,
    ADD COLUMN oauth_callback_hash bytea;
-- Keep the destination and event set fixed for connection callbacks across rolling releases.
ALTER TABLE webhook_endpoints ADD CONSTRAINT webhook_connection_callback CHECK (
    oauth_application_id IS DISTINCT FROM '0a4d027d-145d-4f58-9fdc-cfe369c0e379'::uuid AND (
        (oauth_grant_id IS NULL AND oauth_callback_hash IS NULL) OR
        (oauth_grant_id IS NOT NULL AND oauth_application_id IS NULL
        AND oauth_callback_hash IS NOT NULL AND octet_length(oauth_callback_hash) = 32
        AND url ~ '^https://api[.]graphkit[.]com/webhooks/email/[0-9a-f-]{36}$'
        AND cardinality(event_types) > 0
        AND event_types <@ ARRAY['campaign.reply_received', 'campaign.email_bounced', 'campaign.unsubscribed']::text[])
    )
) NOT VALID;
CREATE UNIQUE INDEX webhook_endpoints_by_grant ON webhook_endpoints (oauth_grant_id) WHERE oauth_grant_id IS NOT NULL;

-- Only an unverified registration retry at the same destination can replace the sealed credentials.
CREATE FUNCTION protect_connection_callback() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.url IS DISTINCT FROM OLD.url OR NEW.oauth_callback_hash IS DISTINCT FROM OLD.oauth_callback_hash
       OR NEW.oauth_grant_id IS DISTINCT FROM OLD.oauth_grant_id THEN
        RETURN NULL;
    END IF;
    IF NEW.secret IS DISTINCT FROM OLD.secret OR NEW.event_types IS DISTINCT FROM OLD.event_types THEN
        IF OLD.verified_at IS NOT NULL OR NEW.verification_token IS NOT DISTINCT FROM OLD.verification_token
           OR NULLIF(NEW.verification_token, '') IS NULL THEN
            RETURN NULL;
        END IF;
    END IF;
    -- Grant-owned challenges change only the token. Workspace edits cannot re-arm or enable a connection.
    IF NEW.secret IS NOT DISTINCT FROM OLD.secret THEN
        IF NEW.verification_token IS DISTINCT FROM OLD.verification_token AND NEW.verification_token <> '' THEN
            RETURN NULL;
        END IF;
        IF NEW.enabled IS DISTINCT FROM OLD.enabled AND
           ((NEW.enabled AND (OLD.auto_disabled_at IS NULL OR NEW.auto_disabled_at IS NOT NULL
             OR NOT NEW.ownership_confirmed OR OLD.verification_token = '' OR NEW.verification_token <> ''))
           OR (NOT NEW.enabled AND NEW.auto_disabled_at IS NULL)) THEN
            RETURN NULL;
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER protect_connection_callback
    BEFORE UPDATE OF url, oauth_callback_hash, oauth_grant_id, secret, event_types, verified_at, enabled ON webhook_endpoints
    FOR EACH ROW WHEN (OLD.oauth_grant_id IS NOT NULL) EXECUTE FUNCTION protect_connection_callback();

-- A live connection permits only its own delete. Parent retirement still cascades during rollback.
CREATE FUNCTION protect_connection_delete() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.oauth_grant_id::text IS DISTINCT FROM current_setting('warmbly.webhook_grant', true)
       AND EXISTS (
           SELECT 1 FROM oauth_access_grants g
           JOIN oauth_applications a ON a.id = g.application_id
           JOIN organizations o ON o.id = g.organization_id
           WHERE g.id = OLD.oauth_grant_id AND g.organization_id = OLD.organization_id
             AND g.revoked_at IS NULL AND a.suspended_at IS NULL AND a.status <> 'disabled'
       ) THEN
        RETURN NULL;
    END IF;
    RETURN OLD;
END;
$$;

CREATE TRIGGER protect_connection_delete BEFORE DELETE ON webhook_endpoints
    FOR EACH ROW WHEN (OLD.oauth_grant_id IS NOT NULL) EXECUTE FUNCTION protect_connection_delete();

CREATE FUNCTION retire_oauth_grant_endpoints() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM webhook_endpoints WHERE oauth_grant_id = NEW.id AND organization_id = NEW.organization_id;
    RETURN NEW;
END;
$$;

CREATE TRIGGER retire_oauth_grant_endpoints AFTER UPDATE OF revoked_at ON oauth_access_grants
    FOR EACH ROW WHEN (OLD.revoked_at IS NULL AND NEW.revoked_at IS NOT NULL)
    EXECUTE FUNCTION retire_oauth_grant_endpoints();

CREATE FUNCTION retire_suspended_app_endpoints() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM webhook_endpoints e USING oauth_access_grants g
    WHERE g.application_id = NEW.id AND e.oauth_grant_id = g.id AND e.organization_id = g.organization_id;
    RETURN NEW;
END;
$$;

CREATE TRIGGER retire_suspended_app_endpoints AFTER UPDATE OF suspended_at, status ON oauth_applications
    FOR EACH ROW WHEN (NEW.suspended_at IS NOT NULL OR NEW.status = 'disabled')
    EXECUTE FUNCTION retire_suspended_app_endpoints();

-- A grant-aware worker must authorize every attempt, including retries enqueued by a previous release.
ALTER TABLE webhook_deliveries DROP CONSTRAINT webhook_deliveries_status_check,
    ADD CONSTRAINT webhook_deliveries_status_check CHECK (
        status IN ('pending', 'grant_pending', 'in_flight', 'delivered', 'failed', 'abandoned')
    ) NOT VALID;

CREATE FUNCTION queue_grant_delivery() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM webhook_endpoints
               WHERE id = NEW.endpoint_id AND organization_id = NEW.organization_id AND oauth_grant_id IS NOT NULL) THEN
        -- Only a worker settling an active claim can requeue the same connection challenge.
        IF TG_OP = 'UPDATE' AND NEW.event_type = 'webhook.test' AND OLD.status <> 'in_flight' THEN
            RETURN NULL;
        END IF;
        NEW.status := 'grant_pending';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER queue_grant_delivery BEFORE INSERT OR UPDATE OF status ON webhook_deliveries
    FOR EACH ROW WHEN (NEW.status = 'pending') EXECUTE FUNCTION queue_grant_delivery();
