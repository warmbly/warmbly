-- Fail the deploy rather than queue mailbox writes behind a lock we cannot get.
SET LOCAL lock_timeout = '10s';

-- When a domain-authentication hold stopped this mailbox's warmup; its length leaves the ramp when the hold ends. NULL when none is running.
ALTER TABLE public.email_accounts
    ADD COLUMN warmup_held_at timestamptz;

-- Holds already running, on a domain that still fails or whose gate has skipped a task; the mailbox last sent before its hold began.
UPDATE public.email_accounts ea
   SET warmup_held_at = LEAST(now(), GREATEST(ea.warmup, (
         SELECT (max(ws.date) + 1)::timestamp AT TIME ZONE 'UTC'
           FROM public.warmup_statistics ws
          WHERE ws.email_account_id = ea.id AND ws.emails_sent > 0)))
  FROM public.warmup_pool_participants p
 WHERE p.email_account_id = ea.id
   AND p.participant_role = 'recipient_only'
   AND ea.status = 'active'
   AND ea.warmup IS NOT NULL
   AND ea.warmup_paused_at IS NULL
   AND (ea.test_mode IS NULL OR ea.test_mode = 'legacy' OR (ea.test_mode = 'diagnostic' AND ea.test_send_enabled))
   AND (ea.auth_failing_since IS NOT NULL
        OR ea.id IN (SELECT t.email_account_id FROM public.tasks t WHERE t.status = 'skipped_domain_auth'));
