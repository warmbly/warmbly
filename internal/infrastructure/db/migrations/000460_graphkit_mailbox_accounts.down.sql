-- Preserve independent links on an application rollback.
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM public.mailbox_vendor_connections WHERE vendor = 'graphkit_account') THEN
        RAISE EXCEPTION 'Independent GraphKit links require the expanded mailbox vendor schema';
    END IF;
END $$;
DROP TRIGGER remember_graphkit_account_disconnect ON public.email_accounts;
DROP FUNCTION public.remember_graphkit_account_disconnect();
ALTER TABLE public.mailbox_vendor_connections
    ADD CONSTRAINT mailbox_vendor_connections_vendor_check CHECK (
        vendor IN ('inboxkit', 'zapmail', 'mailforge', 'infraforge', 'maildoso', 'cheapinboxes', 'scaledmail', 'graphkit')
    ) NOT VALID,
    DROP CONSTRAINT mailbox_vendor_connections_kind_check;
DROP FUNCTION public.mailbox_vendor_name(text);
