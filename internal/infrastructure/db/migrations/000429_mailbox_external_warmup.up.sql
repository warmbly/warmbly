-- Set by the owner when another service warms this mailbox; the Advisor then stops asking to turn Warmbly warmup on.
ALTER TABLE email_accounts
    ADD COLUMN IF NOT EXISTS external_warmup boolean NOT NULL DEFAULT false;
