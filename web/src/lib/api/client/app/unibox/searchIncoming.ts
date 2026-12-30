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
  // Older servers must fail this view instead of silently ignoring the filter.
  const path = p.waitingOnMe ? "/unibox/waiting-on-me" : "/unibox";
  const qs = searchQuery(p).toString();
  return Request<UniboxListResponse>({
    method: "GET",
    url: `${path}${qs ? `?${qs}` : ""}`,
    authorization: true,
    signal,
  });
}
