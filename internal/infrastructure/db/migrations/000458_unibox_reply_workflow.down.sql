DROP TABLE unibox_archive_queue;
DROP TABLE unibox_thread_updates;
ALTER TABLE unibox_thread_labels DROP COLUMN explicitly_applied;
ALTER TABLE inbox_tag_results DROP COLUMN draft_skip_reason;
ALTER TABLE tasks DROP COLUMN confirmed_sent_at;
ALTER TABLE users DROP COLUMN draft_on_empty_reply;
ALTER TABLE categories DROP COLUMN clear_on_reply;
ALTER TABLE unibox_emails DROP COLUMN thread_archived_at, DROP COLUMN ai_draft_skip_reason;
ALTER TABLE organizations DROP COLUMN inbox_agent_all_replies, DROP COLUMN ai_language;
