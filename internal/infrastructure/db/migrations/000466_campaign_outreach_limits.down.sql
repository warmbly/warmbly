DROP TRIGGER campaign_social_outreach_limit ON public.social_actions;
DROP TRIGGER campaign_email_outreach_limit ON public.campaign_contact_progress;
DROP FUNCTION public.guard_outreach_reservation();
DROP FUNCTION public.outreach_exclusion(uuid, uuid, uuid, text, integer, boolean);
DROP FUNCTION public.outreach_touched(uuid, uuid, uuid);
DROP FUNCTION public.outreach_company_key(text, text, jsonb);
ALTER TABLE public.campaigns DROP COLUMN exclude_contacted, DROP COLUMN max_per_company;
