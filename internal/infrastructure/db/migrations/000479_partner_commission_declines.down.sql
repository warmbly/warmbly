DROP INDEX public.organization_tolt_pending_declines;
ALTER TABLE public.organization_tolt_payments DROP COLUMN decline_by, DROP COLUMN decline_reason;
