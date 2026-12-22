ALTER TABLE email_tasks
    ADD COLUMN IF NOT EXISTS quoted_html text NOT NULL DEFAULT '',
    ADD COLUMN IF NOT EXISTS quoted_plain text NOT NULL DEFAULT '';

-- Set when a warmup reply quoted its parent, so the next reply nests exactly the history this one carried.
ALTER TABLE warmup_tasks
    ADD COLUMN IF NOT EXISTS quoted_parent boolean NOT NULL DEFAULT false;
