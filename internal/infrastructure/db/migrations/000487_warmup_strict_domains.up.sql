-- Recipient domains at Google, Microsoft or Yahoo whose own filter junks far more warmup than the same senders see elsewhere there.
-- Instance-wide and rebuilt by the warmup health sweep, so it holds nothing a workspace owns.
CREATE TABLE public.warmup_strict_domains (
    domain text PRIMARY KEY,
    recipient_group text NOT NULL,
    delivered integer NOT NULL,
    spam integer NOT NULL,
    expected_spam double precision NOT NULL,
    since timestamp with time zone DEFAULT now() NOT NULL,
    evaluated_at timestamp with time zone DEFAULT now() NOT NULL
);
