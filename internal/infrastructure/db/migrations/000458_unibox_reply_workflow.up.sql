ALTER TABLE organizations
    ADD COLUMN ai_language text NOT NULL DEFAULT '',
    ADD COLUMN inbox_agent_all_replies boolean NOT NULL DEFAULT false;

ALTER TABLE unibox_emails ADD COLUMN ai_draft_skip_reason text;
ALTER TABLE categories ADD COLUMN clear_on_reply boolean;
ALTER TABLE users ADD COLUMN draft_on_empty_reply boolean NOT NULL DEFAULT false;
ALTER TABLE tasks ADD COLUMN confirmed_sent_at timestamptz;
ALTER TABLE inbox_tag_results ADD COLUMN draft_skip_reason text;
