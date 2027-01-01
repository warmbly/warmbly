-- Periods in which a recipient domain at Google or Microsoft junked far more warmup than the same senders saw elsewhere there.
-- Instance-wide and maintained by the warmup health sweep, so it holds nothing a workspace owns. An ended period is kept while the ramp can still look back on it.
CREATE TABLE public.warmup_strict_domains (
    domain text NOT NULL,
    since timestamp with time zone DEFAULT now() NOT NULL,
    ended_at timestamp with time zone,
    recipient_group text NOT NULL,
    delivered integer NOT NULL,
    spam integer NOT NULL,
    expected_spam double precision NOT NULL,
    evaluated_at timestamp with time zone DEFAULT now() NOT NULL,
    PRIMARY KEY (domain, since)
);

CREATE UNIQUE INDEX warmup_strict_domains_open_key ON public.warmup_strict_domains (domain) WHERE ended_at IS NULL;
