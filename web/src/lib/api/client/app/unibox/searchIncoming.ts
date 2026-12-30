import Request from "../../Request";
import { searchQuery } from "./searchQuery";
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
  const usp = searchQuery(p);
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
