import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";
import getThreadIds from "./getThreadIds";

/** Pages of 10,000 one lookup reads from a folder before it gives up. */
const MAX_PAGES = 5;

/** Which of `wanted` the list holds, reading on only until each one is found. */
async function listedAmong(wanted: string[], params: UniboxSearchParams): Promise<Set<string>> {
  const missing = new Set(wanted);
  const found = new Set<string>();
  let cursor: string | undefined;
  for (let page = 0; missing.size > 0; page++) {
    if (page === MAX_PAGES) throw new Error("Too many conversations to look through");
    const { data, pagination } = await getThreadIds({ ...params, cursor });
    for (const id of data) if (missing.delete(id)) found.add(id);
    if (!pagination.has_more || !pagination.next_cursor) break;
    cursor = pagination.next_cursor;
  }
  return found;
}

/**
 * Which of these conversations are filed in Archive, or null when that could
 * not be read. A list row does not say, and a list's filters match single
 * messages, so whole conversations are looked up without them. `sortBy` starts
 * at the end the rows came from.
 */
export default async function archivedAmong(
  threadIds: string[],
  sortBy?: UniboxSearchParams["sortBy"],
): Promise<ReadonlySet<string> | null> {
  const base = { sortBy, snoozed: "any" } as const;
  try {
    // A conversation with any mail in Inbox belongs there, whatever else is archived.
    const inInbox = await listedAmong(threadIds, { ...base, folder: "inbox" });
    return await listedAmong(threadIds.filter((id) => !inInbox.has(id)), { ...base, folder: "archive" });
  } catch {
    return null;
  }
}
