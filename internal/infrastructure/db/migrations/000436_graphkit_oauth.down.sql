DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM webhook_endpoints WHERE oauth_grant_id IS NOT NULL)
       OR EXISTS (SELECT 1 FROM oauth_access_grants WHERE application_id = '0a4d027d-145d-4f58-9fdc-cfe369c0e379')
       OR EXISTS (SELECT 1 FROM oauth_authorization_codes WHERE application_id = '0a4d027d-145d-4f58-9fdc-cfe369c0e379' AND expires_at > now()) THEN
        RAISE EXCEPTION 'Retain the OAuth schema while connections exist';
    END IF;
END;
$$;

DROP TRIGGER retire_oauth_grant_endpoints ON oauth_access_grants;
DROP FUNCTION retire_oauth_grant_endpoints();
ALTER TABLE webhook_endpoints DROP COLUMN oauth_grant_id;
DELETE FROM oauth_applications WHERE id = '0a4d027d-145d-4f58-9fdc-cfe369c0e379' AND client_id = 'wmcid_graphkit';
