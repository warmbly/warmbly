-- Refuse to roll back while deletion is still owed. These rows are the only
-- remaining record of which objects a deleted workspace left in the blob store;
-- dropping the table makes removing them permanently impossible. Let the queue
-- drain first (the job clears a row as soon as its object is gone), then run
-- this again. The lock is taken first and held until the DROP commits, so a
-- workspace deletion cannot queue a row between the count and the drop.
LOCK TABLE public.workspace_object_erasures IN ACCESS EXCLUSIVE MODE;

DO $$
DECLARE owed integer;
BEGIN
    SELECT count(*) INTO owed FROM public.workspace_object_erasures;
    IF owed > 0 THEN
        RAISE EXCEPTION
            'refusing to roll back: % workspace object erasure(s) still owed. Dropping them loses the only record of those deleted workspaces'' stored files, so they could never be removed. Wait for the workspace_object_erasure job to drain the queue, then retry.', owed;
    END IF;
END $$;

DROP TABLE IF EXISTS public.workspace_object_erasures;
