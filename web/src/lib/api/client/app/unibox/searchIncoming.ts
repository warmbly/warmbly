import { addDays, startOfDay } from "date-fns";
import Request from "../../Request";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";

export interface UniboxListRow {
  id: string;
  email_id: string;
  thread_id: string;
  campaign_id?: string;
  from_addr: string[];
  to_addr: string[];
  subject: string;
  snippet: string;
  internal_date: Date;
  seen: boolean;
  /** Messages in the conversation behind this row (1 = singleton). */
  message_count: number;
  /** True if any message in the thread is unread (bold the whole row). */
  has_unread: boolean;
  /** Conversation labels (categories) assigned to the thread. */
  labels: { id: string; title: string; color: string }[];
}

interface UniboxListResponse {
  data: UniboxListRow[];
  pagination: {
    has_more: boolean;
    next_cursor: string | null;
  };
}

export default async function searchIncoming(
  p: UniboxSearchParams = {},
  signal?: AbortSignal,
): Promise<UniboxListResponse> {
  const usp = new URLSearchParams();
  // The free-text param is still named `subject` for compatibility, but the
  // server matches it against the subject, the preview, the message body and
  // the people on the message.
  if (p.query) usp.set("subject", p.query);
  if (p.from) usp.set("from", p.from);
  if (p.address) usp.set("address", p.address);
  if (p.direction) usp.set("direction", p.direction);
  if (p.accountIds && p.accountIds.length > 0) {
    // Backend accepts comma-separated email_ids and falls back to a
    // single email_id for legacy callers; we always use the multi form.
    usp.set("email_ids", p.accountIds.join(","));
  }
  // The server resolves a tag to the workspace's mailboxes carrying it.
  if (p.tagId) usp.set("tag_ids", p.tagId);
  // A server without campaign_ids still narrows to the first campaign.
  const campaignId = p.campaignId ?? p.campaignIds?.[0];
  if (campaignId) usp.set("campaign_id", campaignId);
  if (!p.campaignId && p.campaignIds && p.campaignIds.length > 1) usp.set("campaign_ids", p.campaignIds.join(","));
  if (p.folder) usp.set("folder", p.folder);
  if (p.includeArchived) usp.set("include_archived", "true");
  if (p.unseen === true) usp.set("unseen", "true");
  if (p.unseen === false) usp.set("read_state", "read");
  if (p.sortBy === "oldest") usp.set("sort", "oldest");
  if (p.snoozed === true) usp.set("snoozed", "true");
  else if (p.snoozed === "any") usp.set("snoozed", "any");
  if (p.awaitingReply) usp.set("awaiting_reply", "true");
  if (p.agentDrafts) usp.set("agent_drafts", "true");
  if (p.categoryIds && p.categoryIds.length > 0) {
    usp.set("category_ids", p.categoryIds.join(","));
  }
  if (p.automated !== undefined) usp.set("automated", String(p.automated));
  // Timestamps keep the calendar's local day boundaries, including on DST changes.
  if (p.since) usp.set("since", startOfDay(p.since).toISOString());
  if (p.until) usp.set("until", addDays(startOfDay(p.until), 1).toISOString());
  if (p.cursor) usp.set("cursor", p.cursor);
  if (p.limit) usp.set("limit", String(p.limit));

  // Older servers must fail these views instead of silently ignoring the filter.
  if (p.noCampaign && p.waitingOnMe) usp.set("waiting_on_me", "true");
  const path = p.noCampaign ? "/unibox/outside-campaigns" : p.waitingOnMe ? "/unibox/waiting-on-me" : "/unibox";
  const qs = usp.toString();
  return Request<UniboxListResponse>({
    method: "GET",
    url: `${path}${qs ? `?${qs}` : ""}`,
    authorization: true,
    signal,
  });
}
