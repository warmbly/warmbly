import Request from "../../Request";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";
import { searchQuery } from "./searchQuery";

export interface ThreadIdsResponse {
  /** Each conversation's thread id, or its message id when it has none. */
  data: string[];
  pagination: {
    has_more: boolean;
    next_cursor: string | null;
  };
}

// GET /unibox/thread-ids names every conversation GET /unibox lists for the
// same filters, in the form the bulk endpoints take in thread_ids.
export default async function getThreadIds(
  p: UniboxSearchParams,
  signal?: AbortSignal,
): Promise<ThreadIdsResponse> {
  const usp = searchQuery(p);
  if (p.waitingOnMe) usp.set("waiting_on_me", "true");
  if (p.noCampaign) usp.set("no_campaign", "true");
  return Request<ThreadIdsResponse>({
    method: "GET",
    url: `/unibox/thread-ids?${usp.toString()}`,
    authorization: true,
    signal,
  });
}
