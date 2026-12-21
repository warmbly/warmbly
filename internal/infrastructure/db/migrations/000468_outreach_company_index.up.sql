-- Bound the index entry size even when imported custom fields are arbitrarily long.
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_contacts_outreach_company
    ON public.contacts (organization_id, md5(public.outreach_company_key(email, company, custom_fields)));
