DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM oauth_access_grants WHERE application_id = '7e2e17ba-bd6e-4dbd-9b96-2d46d725b802')
       OR EXISTS (SELECT 1 FROM oauth_authorization_codes WHERE application_id = '7e2e17ba-bd6e-4dbd-9b96-2d46d725b802' AND expires_at > now()) THEN
        RAISE EXCEPTION 'Retain the GraphKit mailbox client while authorizations exist';
    END IF;
END;
$$;

DELETE FROM oauth_applications WHERE id = '7e2e17ba-bd6e-4dbd-9b96-2d46d725b802' AND client_id = 'wmcid_graphkit_mailboxes';
