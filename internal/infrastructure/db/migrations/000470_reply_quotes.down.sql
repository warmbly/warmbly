ALTER TABLE warmup_tasks DROP COLUMN IF EXISTS quoted_parent;

ALTER TABLE email_tasks
    DROP COLUMN IF EXISTS quoted_plain,
    DROP COLUMN IF EXISTS quoted_html;
