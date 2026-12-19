CREATE TABLE public.graphkit_auto_add_exclusions (
    connection_id uuid NOT NULL REFERENCES public.mailbox_vendor_connections (id) ON DELETE CASCADE,
    vendor_mailbox_id text NOT NULL CHECK (vendor_mailbox_id <> ''),
    PRIMARY KEY (connection_id, vendor_mailbox_id)
);

-- Only workers that understand exclusions read the saved preference.
ALTER TABLE public.mailbox_vendor_connections ADD COLUMN graphkit_auto_add boolean;

CREATE FUNCTION public.protect_graphkit_auto_add() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE public.mailbox_vendor_connections
       SET graphkit_auto_add = auto_add, auto_add = false
     WHERE id = NEW.connection_id AND vendor = 'graphkit' AND graphkit_auto_add IS NULL;
    RETURN NEW;
END;
$$;

CREATE TRIGGER protect_graphkit_auto_add AFTER INSERT ON public.graphkit_auto_add_exclusions
    FOR EACH ROW EXECUTE FUNCTION public.protect_graphkit_auto_add();

CREATE FUNCTION public.set_graphkit_auto_add() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.graphkit_auto_add := NEW.auto_add;
    NEW.auto_add := false;
    RETURN NEW;
END;
$$;

CREATE TRIGGER set_graphkit_auto_add BEFORE UPDATE OF auto_add ON public.mailbox_vendor_connections
    FOR EACH ROW WHEN (OLD.graphkit_auto_add IS NOT NULL AND OLD.vendor = 'graphkit')
    EXECUTE FUNCTION public.set_graphkit_auto_add();
