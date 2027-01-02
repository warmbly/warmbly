// The unibox bulk endpoints refuse more than this many ids per request
// (errx.ErrSeenMax, SnoozeMaxThreads), so a large selection goes in batches.
export const UNIBOX_BULK_MAX = 500;

/** A batched action that stopped partway: the first `done` items did go through. */
export class PartialBulkError extends Error {
    readonly done: number;
    constructor(done: number, cause: unknown) {
        super((cause as { message?: string } | null)?.message ?? "The action stopped partway", { cause });
        this.name = "PartialBulkError";
        this.done = done;
    }
}

/** Runs `send` once per slice, in order; the first failure stops the rest. */
export async function inChunks<T>(
    items: T[],
    size: number,
    send: (chunk: T[]) => Promise<unknown>,
): Promise<void> {
    for (let i = 0; i < items.length; i += size) {
        try {
            await send(items.slice(i, i + size));
        } catch (err) {
            throw i > 0 ? new PartialBulkError(i, err) : err;
        }
    }
}

/** Slices two id lists in step, so each request stays under the cap for both. */
export function pairedChunks(
    a: string[],
    b: string[],
    size: number,
): { a: string[]; b: string[] }[] {
    const n = Math.max(1, Math.ceil(a.length / size), Math.ceil(b.length / size));
    return Array.from({ length: n }, (_, i) => ({
        a: a.slice(i * size, (i + 1) * size),
        b: b.slice(i * size, (i + 1) * size),
    }));
}

/** Runs `send` once per slice of both lists, in order; a failure after the first counts the conversations done. */
export async function inPairedChunks(
    ids: string[],
    threadIds: string[],
    send: (ids: string[], threadIds: string[]) => Promise<unknown>,
): Promise<void> {
    let done = 0;
    for (const part of pairedChunks(ids, threadIds, UNIBOX_BULK_MAX)) {
        try {
            await send(part.a, part.b);
        } catch (err) {
            throw done > 0 ? new PartialBulkError(done, err) : err;
        }
        done += part.b.length;
    }
}
