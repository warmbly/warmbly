DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM graphkit_workspace_connections)
       OR EXISTS (SELECT 1 FROM oauth_access_grants WHERE application_id = '19ff72d9-a1c9-46e1-bd42-d7f5301e1a1e')
       OR EXISTS (SELECT 1 FROM oauth_authorization_codes WHERE application_id = '19ff72d9-a1c9-46e1-bd42-d7f5301e1a1e' AND expires_at > now()) THEN
        RAISE EXCEPTION 'Retain the GraphKit workspace client while authorizations exist';
    END IF;
END;
$$;

DROP TABLE graphkit_workspace_connections;
DELETE FROM oauth_applications WHERE id = '19ff72d9-a1c9-46e1-bd42-d7f5301e1a1e' AND client_id = 'wmcid_graphkit_workspace';
ALTER TABLE oauth_applications DROP CONSTRAINT oauth_applications_status_check,
    ADD CONSTRAINT oauth_applications_status_check CHECK (
        status IN ('active', 'disabled') OR
        (status = 'issuer_bound' AND is_public AND organization_id IS NULL AND created_by IS NULL)
    ) NOT VALID;
