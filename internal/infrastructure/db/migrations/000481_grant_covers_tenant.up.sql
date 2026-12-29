-- True on a grant the tenant's own administrator proved to this workspace, which
-- then covers domains added to the tenant later. False on one that covers only the
-- domains it was recorded with. NULL reads as false and marks a row written by a
-- release without the column, which the hourly grant check settles from the audit trail.
ALTER TABLE public.mailbox_domain_grants
    ADD COLUMN covers_tenant boolean;

-- Only an administrator's proof writes a create entry for a grant.
UPDATE public.mailbox_domain_grants g
SET covers_tenant = true
WHERE EXISTS (
    SELECT 1 FROM public.audit_logs a
    WHERE a.organization_id = g.organization_id
      AND a.entity_type = 'mailbox_grant'
      AND a.entity_id = g.id
      AND a.action = 'create'
);
