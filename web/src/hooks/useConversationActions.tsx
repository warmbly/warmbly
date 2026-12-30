// The actions a conversation carries, wherever it is shown.
//
// The thread header, the list row and the selection bar offer the same set, so
// the copy, the undo toast and the cache handling live here once rather than
// three times. Everything takes a SET of thread ids: one row is the
// one-element case, and a selection is one round trip rather than one per row.
//
// Addressing by thread rather than by message id is deliberate. A list row
// knows its conversation and not the ids inside it, and filing part of a
// conversation leaves it in the view it was filed out of, which is exactly
// what "Archive does nothing" looked like.

import React from "react";
import toast from "react-hot-toast/headless";
import { useQueryClient } from "@tanstack/react-query";

import useMarkSeen from "@/lib/api/hooks/app/unibox/useMarkSeen";
import useMoveFolder from "@/lib/api/hooks/app/unibox/useMoveFolder";
import moveFolderRequest, {
    type FilableFolder,
} from "@/lib/api/client/app/unibox/moveFolder";
import { PartialBulkError, UNIBOX_BULK_MAX } from "@/lib/api/client/app/unibox/chunks";
import { removeThreadsFromLists } from "@/lib/api/hooks/app/unibox/listCache";
import {
    snoozeThreads,
    unsnoozeThreads,
} from "@/lib/api/client/app/unibox/snoozeThread";
import { SNOOZE_MAX_MS } from "@/lib/unibox/snooze";
import { useConfirm } from "@/hooks/context/confirm";
import { useAppStore } from "@/stores";

// Filing copy, per destination. "Deleted" is deliberately not said anywhere:
// Delete moves the message to Trash, here and in the mailbox.
const FILE_COPY: Record<FilableFolder, { done: string; failed: string }> = {
    archive: { done: "Archived", failed: "Couldn't archive" },
    trash: { done: "Moved to Trash", failed: "Couldn't move to Trash" },
    inbox: { done: "Moved to Inbox", failed: "Couldn't move to Inbox" },
};

function plural(n: number, one: string): string {
    return n === 1 ? one : `${n.toLocaleString()} conversations`;
}

// A large selection goes in batches, so a failure can leave the first ones done.
function partlyDone(done: string, err: unknown, total: number, rest = " The rest are back in the list."): string | null {
    if (!(err instanceof PartialBulkError)) return null;
    return `${done} ${err.done.toLocaleString()} of ${total.toLocaleString()}.${rest}`;
}

/**
 * Which of these conversations are filed in Archive now, so filing them again
 * skips them and Undo puts them back there. Null when that could not be read.
 */
export type ArchivedLookup = (threadIds: string[]) => Promise<ReadonlySet<string> | null> | ReadonlySet<string>;

const NONE: ReadonlySet<string> = new Set();
const noneArchived: ArchivedLookup = () => NONE;

export interface ConversationActions {
    /** Archive / Trash / Move to inbox. Optional ids cover a loaded thread. */
    file: (threadIds: string[], folder: FilableFolder, ids?: string[]) => Promise<void>;
    /**
     * Trash for a selection. Asks first when it reaches past the loaded rows
     * (`everything`); onStart runs once it goes ahead.
     */
    trashSelection: (threadIds: string[], everything: boolean, onStart: () => void) => void;
    setSeen: (threadIds: string[], seen: boolean) => Promise<void>;
    snooze: (threadIds: string[], until: Date) => Promise<void>;
    unsnooze: (threadIds: string[]) => Promise<void>;
    filing: boolean;
}

export function useConversationActions(archivedOf: ArchivedLookup = noneArchived): ConversationActions {
    const queryClient = useQueryClient();
    const moveFolder = useMoveFolder();
    const markSeen = useMarkSeen();
    const confirm = useConfirm();

    // One click and the conversations are gone from the list, so the way back
    // belongs on screen. The undo calls the endpoint directly rather than the
    // mutation: whatever offered it may have unmounted by the time it is
    // clicked, and react-query drops an unmounted observer's callbacks.
    const offerUndo = React.useCallback(
        (message: string, threadIds: string[], archived: ReadonlySet<string>) => {
            const undo = async () => {
                const toArchive = threadIds.filter((id) => archived.has(id));
                const toInbox = threadIds.filter((id) => !archived.has(id));
                // Several requests take a moment; the message that offered Undo is already gone.
                const id = threadIds.length > UNIBOX_BULK_MAX ? toast.loading("Moving back…") : undefined;
                try {
                    if (toInbox.length > 0) await moveFolderRequest({ threadIds: toInbox, folder: "inbox" });
                    if (toArchive.length > 0) await moveFolderRequest({ threadIds: toArchive, folder: "archive" });
                    toast.success(
                        toArchive.length === 0 ? "Moved back to Inbox" : toInbox.length === 0 ? "Moved back to Archive" : "Moved back",
                        { id },
                    );
                } catch {
                    toast.error(threadIds.length === 1 ? "Couldn't undo" : "Couldn't undo everything. Some conversations may still be filed.", { id });
                } finally {
                    // Some batches may have gone through before a failure.
                    queryClient.invalidateQueries({ queryKey: ["unibox"] });
                }
            };
            toast((t) => (
                <span className="flex items-center gap-3 text-[12.5px] text-slate-700">
                    {message}
                    <button
                        type="button"
                        onClick={() => {
                            toast.dismiss(t.id);
                            void undo();
                        }}
                        className="h-6 px-2 rounded-md border border-slate-200 hover:border-slate-300 text-[11.5px] font-medium text-sky-700 hover:bg-sky-50 transition-colors"
                    >
                        Undo
                    </button>
                </span>
            ));
        },
        [queryClient],
    );

    const file = React.useCallback(
        async (threadIds: string[], folder: FilableFolder, ids?: string[]) => {
            if (threadIds.length === 0) return;
            const copy = FILE_COPY[folder];
            let archived: ReadonlySet<string> | null = NONE;
            let sent = threadIds;
            // Read before the move, which changes the answer.
            const narrow = async () => {
                const known = await archivedOf(threadIds);
                archived = known;
                if (known && folder === "archive") sent = threadIds.filter((id) => !known.has(id));
                return sent;
            };
            try {
                await moveFolder.mutateAsync({ ids, folder, threadIds, narrow: folder === "inbox" ? undefined : narrow });
                if (sent.length === 0) {
                    toast.success("Already archived");
                    return;
                }
                const done = sent.length === 1 ? copy.done : `${copy.done} ${sent.length.toLocaleString()}`;
                // Without knowing where they came from, Undo could pull archived mail into the Inbox.
                if (folder === "inbox" || !archived) toast.success(done);
                else offerUndo(done, sent, archived);
            } catch (err) {
                // The rows left the list on click; the refetch is putting them
                // back, and the toast has to say so or it reads as a glitch.
                toast.error(
                    partlyDone(copy.done, err, sent.length) ??
                        (sent.length === 1
                            ? `${copy.failed}. It's back in the list.`
                            : `${copy.failed} ${sent.length.toLocaleString()} conversations. They're back in the list.`),
                );
            }
        },
        [archivedOf, moveFolder, offerUndo],
    );

    const trashSelection = React.useCallback(
        (threadIds: string[], everything: boolean, onStart: () => void) => {
            const go = () => {
                onStart();
                void file(threadIds, "trash");
            };
            if (!everything) return go();
            confirm.show(
                `Move ${plural(threadIds.length, "1 conversation")} to Trash? This includes conversations that are not loaded in the list.`,
                go,
                undefined,
                { confirmLabel: "Move to Trash" },
            );
        },
        [confirm, file],
    );

    const setSeen = React.useCallback(
        async (threadIds: string[], seen: boolean) => {
            if (threadIds.length === 0) return;
            // An open reader marks what it shows as read, so unread closes it.
            const store = useAppStore.getState();
            if (!seen && store.selectedThreadId && threadIds.includes(store.selectedThreadId)) {
                store.setSelectedThreadId(null);
            }
            const state = seen ? "read" : "unread";
            try {
                await markSeen.mutateAsync({ threadIds, seen });
                if (threadIds.length > 1) toast.success(`${plural(threadIds.length, "Conversation")} marked as ${state}`);
            } catch (err) {
                toast.error(
                    partlyDone(`Marked as ${state}:`, err, threadIds.length, "") ??
                        `Couldn't mark ${plural(threadIds.length, "the conversation")} as ${state}`,
                );
            }
        },
        [markSeen],
    );

    const snooze = React.useCallback(
        async (threadIds: string[], until: Date) => {
            if (threadIds.length === 0) return;
            if (
                Number.isNaN(until.getTime()) ||
                until.getTime() <= Date.now() + 5_000
            ) {
                toast.error("Pick a future time (a few seconds out, please)");
                return;
            }
            if (until.getTime() - Date.now() > SNOOZE_MAX_MS) {
                toast.error("Snooze can't be more than 90 days out");
                return;
            }
            // Gone from the list the moment it is snoozed; the refetch confirms
            // it, and on error that same refetch is the rollback.
            const filing = await removeThreadsFromLists(queryClient, threadIds, "snooze");
            try {
                await snoozeThreads(threadIds, until);
                filing.settle();
                toast.success(
                    threadIds.length === 1
                        ? "Snoozed"
                        : `Snoozed ${threadIds.length.toLocaleString()}`,
                );
            } catch (err) {
                filing.abort();
                toast.error(partlyDone("Snoozed", err, threadIds.length) ?? "Couldn't snooze");
            } finally {
                queryClient.invalidateQueries({ queryKey: ["unibox"] });
            }
        },
        [queryClient],
    );

    const unsnooze = React.useCallback(
        async (threadIds: string[]) => {
            if (threadIds.length === 0) return;
            try {
                await unsnoozeThreads(threadIds);
                toast.success(threadIds.length === 1 ? "Un-snoozed" : `Un-snoozed ${threadIds.length.toLocaleString()}`);
            } catch (err) {
                toast.error(partlyDone("Un-snoozed", err, threadIds.length, " The rest are still snoozed.") ?? "Couldn't un-snooze");
            } finally {
                queryClient.invalidateQueries({ queryKey: ["unibox"] });
            }
        },
        [queryClient],
    );

    return { file, trashSelection, setSeen, snooze, unsnooze, filing: moveFolder.isPending };
}
