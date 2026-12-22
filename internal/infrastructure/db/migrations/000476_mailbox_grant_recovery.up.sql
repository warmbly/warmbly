SET LOCAL lock_timeout = '10s';

-- One refreshed token per mailbox, exactly as its worker sealed it, waiting to be stored.
CREATE TABLE public.mailbox_grant_recovery (
    email_account_id uuid PRIMARY KEY REFERENCES public.email_accounts(id) ON DELETE CASCADE,
    sealed_token text NOT NULL,
    -- Same type as the email_accounts_oauth columns these two are compared with.
    expires_at timestamp without time zone NOT NULL,
    parked_at timestamp without time zone NOT NULL DEFAULT now(),
    attempts integer NOT NULL DEFAULT 0,
    next_attempt_at timestamp with time zone NOT NULL DEFAULT now()
);

CREATE INDEX idx_mailbox_grant_recovery_due ON public.mailbox_grant_recovery (next_attempt_at);
