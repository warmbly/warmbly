// Parameters for the inbox search endpoint (GET /unibox).
// Mirrors backend models.MailSearchParams. Empty / undefined fields are
// stripped before serialization so the URL stays clean.

/** Canonical mail folders, mirroring the backend Folder* constants. */
export type UniboxFolder =
  | "inbox"
  | "sent"
  | "drafts"
  | "archive"
  | "spam"
  | "trash";

export const UNIBOX_FOLDERS: UniboxFolder[] = [
  "inbox",
  "sent",
  "drafts",
  "archive",
  "spam",
  "trash",
];

export interface UniboxSearchParams {
  /**
   * Free text. Matched against the subject, the preview, the message body,
   * and the sender and recipients. Quoted phrases, OR and -exclusion work;
   * a half-typed word matches as a prefix.
   */
  query?: string;
  from?: string; // Sender substring
  /** Exact address match against sender or recipients (compose history). */
  address?: string;
  /** Message direction relative to our mailboxes. */
  direction?: "sent" | "received";
  /**
   * Selected account IDs. The server filters with email_id IN (…).
   */
  accountIds?: string[];
  /**
   * A mailbox tag, sent as `tag_ids`: the server keeps conversations in
   * mailboxes carrying it, intersected with `accountIds` when both are set.
   */
  tagId?: string;
  /** Conversations linked to a send from this campaign. */
  campaignId?: string;
  /** Conversations linked to a send from any of these campaigns. */
  campaignIds?: string[];
  /** Conversations linked to no campaign send at all. */
  noCampaign?: boolean;
  unseen?: boolean; // true = unread, false = read, omitted = both
  /**
   * Snoozed scope. true = only snoozed threads; undefined = exclude
   * snoozed (default inbox view); "any" = no snooze filter at all
   * (debug only).
   */
  snoozed?: true | "any";
  /**
   * Folder scope. Undefined = every working folder: spam, trash and archive
   * all stay out, so filing a conversation takes it out of every view the
   * workspace reads from and not only the Inbox folder.
   */
  folder?: UniboxFolder;
  /**
   * Put filed conversations back into an unscoped list. Only "All mail" and
   * reference reads (the composer's history panel) ask for it; a working view
   * that included archived mail would make Archive look like it did nothing.
   */
  includeArchived?: boolean;
  /** Awaiting reply: threads where the last message was from us. */
  awaitingReply?: boolean;
  /** Inbox or a mailbox, with the most recent message sent by someone else. */
  waitingOnMe?: boolean;
  /** Agent drafts: threads with a pending inbox-agent reply draft. */
  agentDrafts?: boolean;
  /**
   * Conversation-label filter. Threads carrying any of these category
   * ids match. Sent to the server as `category_ids`.
   */
  categoryIds?: string[];
  /**
   * Conversations no person wrote in (security alerts, bounces, autoresponders):
   * true lists only those, false leaves them out, undefined is both.
   */
  automated?: boolean;
  since?: Date; // From date
  until?: Date; // To date
  datePreset?: "today" | "week" | "month" | "custom";
  sortBy?: "newest" | "oldest";
  cursor?: string;
  limit?: number;
}
