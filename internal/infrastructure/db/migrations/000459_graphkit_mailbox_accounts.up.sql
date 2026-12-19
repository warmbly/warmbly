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
