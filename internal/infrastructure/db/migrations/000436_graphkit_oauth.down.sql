DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM oauth_applications WHERE status = 'issuer_bound' AND client_id <> 'wmcid_graphkit')
       OR EXISTS (SELECT 1 FROM webhook_endpoints WHERE oauth_grant_id IS NOT NULL)
       OR EXISTS (SELECT 1 FROM oauth_access_grants WHERE application_id = '0a4d027d-145d-4f58-9fdc-cfe369c0e379')
       OR EXISTS (SELECT 1 FROM oauth_authorization_codes WHERE application_id = '0a4d027d-145d-4f58-9fdc-cfe369c0e379' AND expires_at > now()) THEN
        RAISE EXCEPTION 'Retain the OAuth schema while connections exist';
    END IF;
END;
$$;

DROP TRIGGER queue_grant_delivery ON webhook_deliveries;
DROP FUNCTION queue_grant_delivery();
ALTER TABLE webhook_deliveries DROP CONSTRAINT webhook_deliveries_status_check,
    ADD CONSTRAINT webhook_deliveries_status_check CHECK (
        status IN ('pending', 'in_flight', 'delivered', 'failed', 'abandoned')
    ) NOT VALID;
DROP TRIGGER retire_suspended_app_endpoints ON oauth_applications;
DROP FUNCTION retire_suspended_app_endpoints();
DROP TRIGGER retire_oauth_grant_endpoints ON oauth_access_grants;
DROP FUNCTION retire_oauth_grant_endpoints();
DROP TRIGGER protect_connection_delete ON webhook_endpoints;
DROP FUNCTION protect_connection_delete();
DROP TRIGGER protect_connection_callback ON webhook_endpoints;
DROP FUNCTION protect_connection_callback();
ALTER TABLE webhook_endpoints DROP CONSTRAINT webhook_connection_callback,
    DROP COLUMN oauth_grant_id, DROP COLUMN oauth_callback_hash;
DELETE FROM oauth_applications WHERE id = '0a4d027d-145d-4f58-9fdc-cfe369c0e379' AND client_id = 'wmcid_graphkit';
ALTER TABLE oauth_applications DROP CONSTRAINT oauth_applications_status_check,
    ADD CONSTRAINT oauth_applications_status_check CHECK (status IN ('active', 'disabled')) NOT VALID;
