// The strip under the list header while a whole screenful is ticked.
//
// All ticks the rows loaded so far, which is rarely the whole view, so this
// says how many that is and offers the rest by number. Once taken, it keeps
// saying that the selection reaches rows nobody has scrolled to.

import useThreadIds from "@/lib/api/hooks/app/unibox/useThreadIds";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";

const LINK = "font-medium underline underline-offset-2 hover:text-sky-700";

interface SelectAllBarProps {
    /** The queries behind the list; Drafts reads two. */
    lists: UniboxSearchParams[];
    /** Conversations selected now. */
    count: number;
    /** Set once the whole view is selected. */
    everything: { total: number; capped: boolean } | null;
    /** "in Inbox", "matching your filters". */
    where: string;
    onSelectAll: (threadIds: string[], capped: boolean) => void;
    onClear: () => void;
}

export function SelectAllBar({ lists, count, everything, where, onSelectAll, onClear }: SelectAllBarProps) {
    return (
        <div
            role="status"
            className="shrink-0 px-3 py-2 bg-sky-50/70 border-b border-sky-100 text-[12px] text-sky-900 flex flex-wrap items-center justify-center gap-x-1.5 gap-y-1 text-center [overflow-wrap:anywhere]"
        >
            {everything ? (
                <>
                    <span>{selectedCopy(count, everything, where)}</span>
                    <button type="button" onClick={onClear} className={LINK}>
                        Clear selection
                    </button>
                </>
            ) : (
                <>
                    <span>
                        <span className="font-medium">{count.toLocaleString()}</span> loaded{" "}
                        {count === 1 ? "conversation" : "conversations"} selected.
                    </span>
                    <SelectRest lists={lists} where={where} onSelectAll={onSelectAll} />
                </>
            )}
        </div>
    );
}

function selectedCopy(count: number, { total, capped }: { total: number; capped: boolean }, where: string): string {
    if (count < total) return `${count.toLocaleString()} of ${total.toLocaleString()} conversations ${where} are selected.`;
    if (count > total) return `${count.toLocaleString()} conversations selected.`;
    return `${capped ? "The first" : "All"} ${total.toLocaleString()} conversations ${where} are selected.`;
}

function SelectRest({ lists, where, onSelectAll }: Pick<SelectAllBarProps, "lists" | "where" | "onSelectAll">) {
    const { data, isError, isFetching, refetch } = useThreadIds(lists);
    if (data && !isError) {
        return (
            <button
                type="button"
                // A list being re-read may name conversations that have since left it.
                disabled={isFetching}
                onClick={() => onSelectAll(data.ids, data.capped)}
                className={`${LINK} disabled:opacity-60`}
            >
                Select {data.capped ? "the first" : "all"} {data.ids.length.toLocaleString()} {where}
            </button>
        );
    }
    if (isError && !isFetching) {
        return (
            <button type="button" onClick={() => void refetch()} className={LINK}>
                Couldn't count the rest. Try again
            </button>
        );
    }
    return <span className="text-sky-700/70">Counting the rest…</span>;
}
