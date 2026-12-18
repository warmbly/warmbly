DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM public.graphkit_auto_add_exclusions) THEN
        RAISE EXCEPTION 'Retain the GraphKit mailbox exclusions while disconnect choices exist';
    END IF;
END;
$$;
DROP TABLE public.graphkit_auto_add_exclusions;
DROP FUNCTION public.protect_graphkit_auto_add();
DROP TRIGGER set_graphkit_auto_add ON public.mailbox_vendor_connections;
DROP FUNCTION public.set_graphkit_auto_add();
UPDATE public.mailbox_vendor_connections SET auto_add=graphkit_auto_add WHERE graphkit_auto_add IS NOT NULL;
ALTER TABLE public.mailbox_vendor_connections DROP COLUMN graphkit_auto_add;
