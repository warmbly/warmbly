-- Why a purchased mailbox failed, when the provider said: domain_in_use is
-- Google refusing a domain that already has an active Google Workspace
-- subscription. NULL is no failure or no known reason. A reader that predates
-- a value must handle it before anything writes it, so the CHECK lists only
-- known ones.
ALTER TABLE public.store_mailboxes
    ADD COLUMN failure_reason text CHECK (failure_reason IN ('domain_in_use'));
