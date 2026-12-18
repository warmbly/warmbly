CREATE TABLE public.graphkit_auto_add_exclusions (
    connection_id uuid NOT NULL REFERENCES public.mailbox_vendor_connections (id) ON DELETE CASCADE,
    vendor_mailbox_id text NOT NULL CHECK (vendor_mailbox_id <> ''),
    PRIMARY KEY (connection_id, vendor_mailbox_id)
);
