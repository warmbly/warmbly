ALTER TABLE organizations
    ADD COLUMN ai_language text NOT NULL DEFAULT '',
    ADD COLUMN inbox_agent_all_replies boolean NOT NULL DEFAULT false;

ALTER TABLE unibox_emails
    ADD COLUMN ai_draft_skip_reason text,
    ADD COLUMN thread_archived_at timestamptz;
ALTER TABLE categories ADD COLUMN clear_on_reply boolean;
ALTER TABLE unibox_thread_labels ADD COLUMN explicitly_applied boolean NOT NULL DEFAULT false;
ALTER TABLE users ADD COLUMN draft_on_empty_reply boolean NOT NULL DEFAULT false;
ALTER TABLE tasks ADD COLUMN confirmed_sent_at timestamptz;
ALTER TABLE inbox_tag_results ADD COLUMN draft_skip_reason text;

-- A dismissed draft needs a refresh only. A sent message also clears task labels.
CREATE TABLE unibox_thread_updates (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    email_account_id uuid NOT NULL REFERENCES email_accounts(id) ON DELETE CASCADE,
    thread_id text NOT NULL,
    sent_at timestamptz,
    provider_copy boolean NOT NULL DEFAULT false,
    available_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX unibox_thread_updates_due ON unibox_thread_updates (available_at, id);
CREATE INDEX unibox_thread_updates_org ON unibox_thread_updates (organization_id);
CREATE INDEX unibox_thread_updates_mailbox ON unibox_thread_updates (email_account_id);

-- An archive starts as a single event. The dispatcher atomically replaces it
-- with webhook deliveries and one job per matching automation or subscription.
CREATE TABLE unibox_archive_queue (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    email_account_id uuid NOT NULL,
    thread_id text NOT NULL,
    archived_at timestamptz NOT NULL DEFAULT now(),
    available_at timestamptz NOT NULL DEFAULT now(),
    automation_id uuid REFERENCES automations(id) ON DELETE CASCADE,
    subscription_id uuid REFERENCES integration_event_subscriptions(id) ON DELETE CASCADE,
    admitted boolean NOT NULL DEFAULT false,
    started_at timestamptz,
    outcome jsonb,
    CHECK (num_nonnulls(automation_id, subscription_id) <= 1)
);
CREATE INDEX unibox_archive_due ON unibox_archive_queue (available_at, id);
CREATE INDEX unibox_archive_org ON unibox_archive_queue (organization_id);
CREATE INDEX unibox_archive_automation ON unibox_archive_queue (automation_id) WHERE automation_id IS NOT NULL;
CREATE INDEX unibox_archive_subscription ON unibox_archive_queue (subscription_id) WHERE subscription_id IS NOT NULL;
