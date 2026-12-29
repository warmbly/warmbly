-- Older workers save only the account ID when a row is still running.
ALTER TABLE public.mailbox_import_rows ADD COLUMN account_updated boolean;
