// Conversations being filed right now, so no list read can bring them back.
//
// A filed row leaves the list on click, before the server has stored it. A read
// that started before the write landed (the next page, a realtime refresh) still
// holds the row, and showing it would undo the click on screen for a moment.
// Every list read therefore goes through searchPage, which drops those rows.

import { useSyncExternalStore } from "react";

import searchIncoming from "@/lib/api/client/app/unibox/searchIncoming";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";
import type { RowExitKind } from "@/lib/unibox/rowMotion";

export interface Filing {
    readonly threadIds: ReadonlySet<string>;
    readonly kind: RowExitKind;
}

interface Entry extends Filing {
    /** When the server confirmed it; reads started later already know. */
    settledAt: number | null;
}

export interface FilingHandle {
    /** The server stored it: later reads are trusted again. */
    settle: () => void;
    /** It failed: the next read puts the rows back. */
    abort: () => void;
}

// Longer than any list read stays in flight.
const KEEP_SETTLED_MS = 60_000;

let entries: readonly Entry[] = [];
let inFlight: readonly Filing[] = [];
const listeners = new Set<() => void>();

function replace(next: readonly Entry[]) {
    entries = next;
    inFlight = next.filter((e) => e.settledAt === null);
    for (const notify of [...listeners]) notify();
}

export function beginFiling(threadIds: string[], kind: RowExitKind): FilingHandle {
    const entry: Entry = { threadIds: new Set(threadIds), kind, settledAt: null };
    const cutoff = Date.now() - KEEP_SETTLED_MS;
    replace([...entries.filter((e) => e.settledAt === null || e.settledAt > cutoff), entry]);
    return {
        settle: () => {
            entry.settledAt = Date.now();
            replace([...entries]);
        },
        abort: () => replace(entries.filter((e) => e !== entry)),
    };
}

/** Whether filing a conversation this way takes it out of the list these filters describe. */
export function leavesList(params: UniboxSearchParams, kind: RowExitKind): boolean {
    if (kind === "snooze") return params.snoozed === undefined;
    if (params.folder) return params.folder !== kind;
    if (kind === "inbox") return false;
    // All mail keeps what was archived; only Trash is out of it.
    return kind === "trash" || !params.includeArchived;
}

type Page = Awaited<ReturnType<typeof searchIncoming>>;

/** Whether a conversation left this list after a read that started at `readAt`. */
export function filedSince(params: UniboxSearchParams, readAt: number): (threadId: string) => boolean {
    const gone = entries.filter(
        (e) => (e.settledAt === null || readAt < e.settledAt) && leavesList(params, e.kind),
    );
    return (threadId) => gone.some((e) => e.threadIds.has(threadId));
}

/** The page without the rows filed since `readAt`, which it cannot know about. */
export function dropFiled(page: Page, params: UniboxSearchParams, readAt: number): Page {
    const filed = filedSince(params, readAt);
    return { ...page, data: (page.data ?? []).filter((row) => !filed(row?.thread_id || row?.id)) };
}

/** One page of a conversation list, without the rows filed since it was asked for. */
export async function searchPage(params: UniboxSearchParams, signal?: AbortSignal) {
    const startedAt = Date.now();
    return dropFiled(await searchIncoming(params, signal), params, startedAt);
}

const subscribe = (notify: () => void) => {
    listeners.add(notify);
    return () => void listeners.delete(notify);
};
const current = () => inFlight;

/** Every filing the server has not answered yet, oldest first. */
export function useFilingsInFlight(): readonly Filing[] {
    return useSyncExternalStore(subscribe, current);
}
