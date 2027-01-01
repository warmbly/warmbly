-- Older readers treat independent accounts as unsupported vendors, never as the organization-wide grant.
ALTER TABLE public.mailbox_vendor_connections
    ADD CONSTRAINT mailbox_vendor_connections_kind_check CHECK (
        vendor IN ('inboxkit', 'zapmail', 'mailforge', 'infraforge', 'maildoso', 'cheapinboxes', 'scaledmail', 'graphkit')
        OR (vendor = 'graphkit_account' AND agency_connection_id IS NULL AND credentials = '')
    ) NOT VALID,
    DROP CONSTRAINT mailbox_vendor_connections_vendor_check;

CREATE FUNCTION public.mailbox_vendor_name(text) RETURNS text
    LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $$
    SELECT CASE WHEN $1 = 'graphkit_account' THEN 'graphkit' ELSE $1 END
$$;

-- Keep disconnects effective across backend versions during a rolling update.
CREATE FUNCTION public.remember_graphkit_account_disconnect() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO public.graphkit_auto_add_exclusions (connection_id, vendor_mailbox_id)
        SELECT id, OLD.vendor_mailbox_id FROM public.mailbox_vendor_connections
        WHERE id = OLD.vendor_connection_id AND organization_id = OLD.organization_id
          AND vendor = 'graphkit_account'
        FOR NO KEY UPDATE
        ON CONFLICT DO NOTHING;
    RETURN OLD;
END;
$$;

CREATE TRIGGER remember_graphkit_account_disconnect AFTER DELETE ON public.email_accounts
    FOR EACH ROW WHEN (OLD.vendor_connection_id IS NOT NULL AND OLD.vendor_mailbox_id <> '')
    EXECUTE FUNCTION public.remember_graphkit_account_disconnect();
