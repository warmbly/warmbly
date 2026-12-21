ALTER TABLE public.campaigns
    ADD COLUMN max_per_company integer NOT NULL DEFAULT 0 CHECK (max_per_company BETWEEN 0 AND 10000),
    ADD COLUMN exclude_contacted boolean NOT NULL DEFAULT false;

-- Explicit company IDs can join subsidiaries with different email domains.
CREATE FUNCTION public.outreach_company_key(addr text, company_name text, fields jsonb)
RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    SELECT coalesce(
        'id:' || nullif(lower(btrim(fields->>'linkedin_company_id')), ''),
        'domain:' || nullif(lower(btrim(fields->>'company_domain', ' .')), ''),
        CASE WHEN lower(split_part(addr, '@', 2)) NOT IN (
            '', 'gmail.com', 'googlemail.com', 'yahoo.com', 'yahoo.de', 'hotmail.com', 'hotmail.de',
            'outlook.com', 'outlook.de', 'live.com', 'live.de', 'msn.com', 'aol.com', 'icloud.com',
            'me.com', 'gmx.com', 'gmx.de', 'gmx.net', 'web.de', 't-online.de', 'freenet.de',
            'posteo.de', 'mailbox.org', 'proton.me', 'protonmail.com', 'mail.com', 'yandex.com'
        ) THEN 'domain:' || lower(split_part(addr, '@', 2)) END,
        'name:' || nullif(lower(btrim(company_name)), '')
    )
$$;

-- An unresolved reservation counts until the worker or GraphKit reports failure.
CREATE FUNCTION public.outreach_touched(org uuid, lead uuid, except_campaign uuid)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.campaign_contact_progress p
        JOIN public.sequences s ON s.id = p.sequence_id
        JOIN public.campaigns ca ON ca.id = p.campaign_id
        WHERE p.contact_id = lead AND ca.organization_id = org
          AND p.campaign_id IS DISTINCT FROM except_campaign
          AND s.kind = 'email' AND coalesce(p.failure_reason, '') = ''
          AND (p.sent_at IS NOT NULL OR p.dispatched_at IS NOT NULL)
    ) OR EXISTS (
        SELECT 1 FROM public.social_actions a
        WHERE a.organization_id = org AND a.contact_id = lead
          AND (except_campaign IS NULL OR a.campaign_id IS DISTINCT FROM except_campaign)
          AND a.status IN ('pending', 'queued', 'running', 'succeeded')
          AND a.type NOT IN ('profile_visit', 'withdraw_invite')
    )
$$;

CREATE FUNCTION public.outreach_exclusion(org uuid, campaign uuid, lead uuid, company_key text, company_limit integer, exclude_prior boolean)
RETURNS text LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF exclude_prior AND public.outreach_touched(org, lead, campaign) THEN
        RETURN 'already_contacted';
    END IF;
    IF company_limit > 0 AND company_key IS NOT NULL AND (
        SELECT count(*) FROM (
            SELECT 1 FROM public.contacts peer
            WHERE peer.organization_id = org AND peer.id <> lead
              AND md5(public.outreach_company_key(peer.email, peer.company, peer.custom_fields)) = md5(company_key)
              AND public.outreach_company_key(peer.email, peer.company, peer.custom_fields) = company_key
              AND public.outreach_touched(org, peer.id, NULL)
            LIMIT company_limit
        ) reached
    ) >= company_limit THEN
        RETURN 'company_limit';
    END IF;
    RETURN '';
END
$$;

-- Serialize the last check across both channels, including older schedulers during a rolling release.
CREATE FUNCTION public.guard_outreach_reservation() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    org uuid;
    company_limit integer;
    exclude_prior boolean;
    company_key text;
BEGIN
    SELECT organization_id, max_per_company, exclude_contacted
      INTO org, company_limit, exclude_prior
      FROM public.campaigns WHERE id = NEW.campaign_id;
    IF company_limit = 0 AND NOT exclude_prior THEN
        RETURN NEW;
    END IF;
    SELECT public.outreach_company_key(email, company, custom_fields) INTO company_key
      FROM public.contacts WHERE id = NEW.contact_id AND organization_id = org;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('outreach:' || org::text || ':' || coalesce(company_key, NEW.contact_id::text), 0));
    IF public.outreach_exclusion(org, NEW.campaign_id, NEW.contact_id, company_key, company_limit, exclude_prior) <> '' THEN
        RETURN NULL;
    END IF;
    RETURN NEW;
END
$$;

-- Both reservation paths use INSERT ... ON CONFLICT, so the guard runs before the upsert.
CREATE TRIGGER campaign_email_outreach_limit BEFORE INSERT ON public.campaign_contact_progress
    FOR EACH ROW WHEN (NEW.dispatch_task_id IS NOT NULL AND NEW.dispatched_at IS NOT NULL AND NEW.sent_at IS NULL)
    EXECUTE FUNCTION public.guard_outreach_reservation();
CREATE TRIGGER campaign_social_outreach_limit BEFORE INSERT ON public.social_actions
    FOR EACH ROW WHEN (NEW.campaign_id IS NOT NULL AND NEW.status = 'pending')
    EXECUTE FUNCTION public.guard_outreach_reservation();
