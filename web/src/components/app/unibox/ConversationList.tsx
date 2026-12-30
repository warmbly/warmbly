// Middle pane of the unibox.
//
// A title row (the scope, its count, the filter button and Compose; on phones
// also the view switcher, since the rail is hidden there), a search row,
// then the rows grouped under quiet Today / Yesterday / This week / Earlier
// headers. Keyboard: j/k step through rows, Enter opens, Esc deselects, and
// `/` focuses search; the `?` modal is where they are listed.
//
// All scope/filter state still lives in the parent page; this component owns
// only its own search box and focused row.

import React from "react";
import { startOfDay, subDays } from "date-fns";
import { AnimatePresence, motion } from "framer-motion";
import toast from "react-hot-toast/headless";
import { useQuery } from "@tanstack/react-query";
import { useVirtualizer } from "@tanstack/react-virtual";
import { CheckIcon, Loader2Icon, PanelLeftIcon, SearchIcon, XIcon } from "lucide-react";
import { AnimatedRow } from "./AnimatedRow";
import { ConversationItem } from "./ConversationItem";
import { SelectAllBar } from "./SelectAllBar";
import { SelectionBar } from "./SelectionBar";
import { useConversationActions, type ArchivedLookup } from "@/hooks/useConversationActions";
import archivedAmong from "@/lib/api/client/app/unibox/archivedAmong";
import useUniboxSearch from "@/lib/api/hooks/app/unibox/useUniboxSearch";
import { leavesList, useFilingsInFlight, type Filing } from "@/lib/api/hooks/app/unibox/filings";
import { MAX_SELECTED } from "@/lib/api/hooks/app/unibox/useThreadIds";
import { nextCursor, nextPageQuery, PAGE_SIZE } from "@/lib/api/hooks/app/unibox/nextPage";
import { MAX_ANIMATED_ROWS, type RowExitKind } from "@/lib/unibox/rowMotion";
import { useShortcutActions } from "@/hooks/useShortcutActions";
import { useScopeReadOnly } from "@/hooks/usePermission";
import useBrowseState from "@/hooks/useBrowseState";
import { inboxBooleanSchema } from "@/lib/browse-inbox";
import useInboxDebouncedValue from "@/hooks/useBrowseDebouncedValue";
import { useScrollMemory } from "@/hooks/useScrollMemory";
import { useAppStore } from "@/stores";
import ComposeButton from "@/components/app/unibox/compose/ComposeButton";
import {
  countUserFilters,
  UniboxFilterButton,
  UniboxFilterChips,
} from "./UniboxFilterPopover";
import { cn } from "@/lib/utils";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";
import { Checkbox } from "@/components/ui/checkbox";

type Bucket = "agent" | "today" | "yesterday" | "week" | "earlier";

const BUCKET_LABELS: Record<Bucket, string> = {
  agent: "Agent drafts",
  today: "Today",
  yesterday: "Yesterday",
  week: "This week",
  earlier: "Earlier",
};

/**
 * The selection with these added, up to what one selection may hold. Ticks left
 * on rows no longer listed make way first: nothing acts on them.
 */
function withPicked(prev: ReadonlySet<string>, ids: string[], listed: ReadonlySet<string> | null): ReadonlySet<string> {
  const crowded = listed && prev.size + ids.length > MAX_SELECTED;
  const out = new Set(crowded ? [...prev].filter((id) => listed.has(id)) : prev);
  for (const id of ids) {
    if (out.size >= MAX_SELECTED) break;
    out.add(id);
  }
  return out;
}

const selectionFull = () =>
  toast.error(`One selection holds up to ${MAX_SELECTED.toLocaleString()} conversations`);

type Row = ReturnType<typeof useUniboxSearch>["emails"][number];
type ListItem =
  | { kind: "header"; key: string; bucket: Bucket }
  | { kind: "row"; key: string; bucket: Bucket; row: Row };
type ShownItem = ListItem & { leaving?: boolean };

// One mounted list entry with its own presence: scrolling it out of range
// unmounts it at once, while one removed from the list still plays its exit.
function VirtualSlot({
  index,
  measure,
  present,
  appear,
  onExitComplete,
  children,
}: {
  index: number;
  measure: (node: HTMLDivElement | null) => void;
  present: boolean;
  appear: boolean;
  onExitComplete: () => void;
  children: React.ReactNode;
}) {
  return (
    <div ref={measure} data-index={index}>
      <AnimatePresence initial={appear} onExitComplete={onExitComplete}>
        {present && children}
      </AnimatePresence>
    </div>
  );
}

const NO_ROWS: ReturnType<typeof useUniboxSearch>["emails"] = [];

// Views where an empty list means the work is done rather than that nothing
// ever landed there.
const CAUGHT_UP_SCOPES = new Set(["folder:inbox", "unread", "awaiting", "all", "no_campaign"]);

interface ConversationListProps {
  /** Identity of the current scope. */
  scopeKey: string;
  scopeLabel: string;
  campaignNames?: ReadonlyMap<string, string>;
  params: UniboxSearchParams;
  /** What the scope alone queries; anything beyond it is a user filter. */
  baseParams: UniboxSearchParams;
  setParams: React.Dispatch<React.SetStateAction<UniboxSearchParams>>;
  /**
   * The search box. Owned by the page rather than here, so widening a search
   * to every folder can switch scope without throwing away what was typed.
   */
  search: string;
  setSearch: (value: string) => void;
  /** Widen to every folder, keeping the query. Absent when already there. */
  onSearchAllMail?: () => void;
  /** Opens the mobile view switcher; the rail is hidden below lg. */
  onOpenScopeSheet?: () => void;
}

export function ConversationList({
  scopeKey,
  scopeLabel,
  campaignNames,
  params,
  baseParams,
  setParams,
  search,
  setSearch,
  onSearchAllMail,
  onOpenScopeSheet,
}: ConversationListProps) {
  const [filtersOpen, setFiltersOpen] = React.useState(false);
  const readOnly = useScopeReadOnly("ACCESS_UNIBOX");

  const searchRef = React.useRef<HTMLInputElement>(null);
  const listRef = React.useRef<HTMLDivElement>(null);
  // State, not a ref: the rows sit in a keyed fragment that remounts when a
  // new result set replaces the previous one, and the sentinel remounts with
  // it. A ref would leave the observer below watching the detached node and
  // auto-pagination would quietly stop, since none of its other dependencies
  // change when both result sets have a next page.
  const [sentinel, setSentinel] = React.useState<HTMLDivElement | null>(null);
  const selectedThreadId = useAppStore((s) => s.selectedThreadId);
  const setSelectedThreadId = useAppStore((s) => s.setSelectedThreadId);
  const setSelectedAccountId = useAppStore((s) => s.setSelectedAccountId);

  // Debounced into the query, immediate in the box: the search text is part of
  // the query key, so a raw binding fires a request and parks a cached page per
  // keystroke.
  const debouncedSearch = useInboxDebouncedValue(search, scopeKey);
  const debouncedFrom = useInboxDebouncedValue(params.from, scopeKey);
  const canWaitOnMe = scopeKey === "folder:inbox" || scopeKey.startsWith("mailbox:");
  const [waitingOnMe, setWaitingOnMe] = useBrowseState(
    `unibox.list.waiting.${canWaitOnMe ? scopeKey : "off"}`, false, inboxBooleanSchema,
  );
  const merged: UniboxSearchParams = React.useMemo(() => {
    const next: UniboxSearchParams = { ...params, from: debouncedFrom?.trim() || undefined };
    if (debouncedSearch.trim()) next.query = debouncedSearch.trim();
    if (canWaitOnMe && waitingOnMe && !next.query && !next.from) next.waitingOnMe = true;
    return next;
  }, [params, debouncedSearch, debouncedFrom, canWaitOnMe, waitingOnMe]);
  /** Identity of the exact list asked for: scope filters, search and sort. */
  const listKey = React.useMemo(() => JSON.stringify(merged), [merged]);

  const emptyScope = params.accountIds?.length === 0 || params.categoryIds?.length === 0;
  const result = useUniboxSearch(merged, scopeKey, !emptyScope);
  const q = emptyScope ? { ...result, emails: [], isPending: false, isFetching: false, hasNextPage: false } : result;

  // Drafts lists threads with a pending inbox-agent draft above the mailbox's own drafts.
  const draftsFolder = params.folder === "drafts" && !emptyScope;
  const agentParams = React.useMemo<UniboxSearchParams>(
    () => ({ ...merged, folder: undefined, agentDrafts: true }),
    [merged],
  );
  const agent = useUniboxSearch(agentParams, `${scopeKey}:agent`, draftsFolder);
  const agentRows = draftsFolder ? agent.emails : NO_ROWS;
  const agentKeys = React.useMemo(
    () => new Set(agentRows.map((r) => r.thread_id || r.id)),
    [agentRows],
  );
  const emails = React.useMemo(
    () =>
      agentRows.length === 0
        ? q.emails
        : [...agentRows, ...q.emails.filter((r) => !agentKeys.has(r.thread_id || r.id))],
    [agentRows, agentKeys, q.emails],
  );
  const totalShown = emails.length;
  const activeFilters = countUserFilters(params, baseParams);

  // ── Multi-select ───────────────────────────────────────────────
  // Thread ids, not row indexes: the list re-orders under a refetch, and an
  // index would then name a different conversation than the one ticked.
  const archivedOf = React.useCallback<ArchivedLookup>(
    // Every other view can hold a conversation with archived mail in it.
    (threadIds) => (merged.folder === "inbox" ? new Set() : archivedAmong(threadIds, merged.sortBy)),
    [merged.folder, merged.sortBy],
  );
  const actions = useConversationActions(archivedOf);
  const [picked, setPicked] = React.useState<ReadonlySet<string>>(
    () => new Set<string>(),
  );
  // `selectMode` is the touch entry point, where there is no hover to reveal a
  // checkbox with. It stays on after the last row is unticked, so unticking
  // one by mistake does not take every box off screen.
  const [selectMode, setSelectMode] = React.useState(false);
  // The whole view was selected, rows not loaded yet included. It describes one
  // exact list, so a changed search or filter ends it.
  const [everything, setEverything] = React.useState<{ listKey: string; total: number; capped: boolean } | null>(null);
  // All was ticked, so the offer to take the whole view stays up while more
  // pages scroll in unticked.
  const [tickedAll, setTickedAll] = React.useState(false);
  // A new scope is a new set of rows; carrying a selection across would apply
  // an action to conversations the user can no longer see.
  const [pickedScope, setPickedScope] = React.useState(scopeKey);
  if (pickedScope !== scopeKey || (everything && everything.listKey !== listKey)) {
    setPickedScope(scopeKey);
    setPicked(new Set<string>());
    setEverything(null);
    setTickedAll(false);
    setSelectMode(false);
  }

  const rowKey = React.useCallback(
    (row: (typeof emails)[number]) => row.thread_id || row.id,
    [],
  );
  // What the bar acts on: only rows still on screen, unless the whole view was
  // asked for by name. A conversation that has left the list (filed by a
  // teammate, snoozed, filtered out) must not be counted, or the bar promises
  // an action on something nobody can see.
  const selectedIds = React.useMemo(
    () => (everything ? [...picked] : emails.map(rowKey).filter((id) => picked.has(id))),
    [emails, picked, rowKey, everything],
  );
  const allSelected = emails.length > 0 && emails.every((r) => picked.has(rowKey(r)));
  const full = selectedIds.length >= MAX_SELECTED;
  const selecting = selectMode || selectedIds.length > 0;
  const clearSelection = React.useCallback(() => {
    setPicked(new Set<string>());
    setEverything(null);
    setTickedAll(false);
    setSelectMode(false);
  }, []);

  // Null while the whole view is selected, where ticks reach rows not listed.
  const listed = React.useMemo(() => (everything ? null : new Set(emails.map(rowKey))), [everything, emails, rowKey]);

  // Shift extends from the last row ticked, the way a file list does.
  const lastPicked = React.useRef<string | null>(null);
  const toggleSelect = React.useCallback(
    (threadId: string, next: boolean, extend: boolean) => {
      // Read the anchor before the updater, not inside it. React may defer an
      // updater to render time, by which point the assignment below has
      // already moved the anchor onto the row being clicked, and a shift-click
      // would extend a range from a row to itself.
      const anchor = lastPicked.current;
      if (next && full) {
        selectionFull();
        return;
      }
      setPicked((prev) => {
        const from = anchor ? emails.findIndex((r) => rowKey(r) === anchor) : -1;
        const to = emails.findIndex((r) => rowKey(r) === threadId);
        let ids = [threadId];
        if (extend && from >= 0 && to >= 0) {
          const [lo, hi] = from < to ? [from, to] : [to, from];
          ids = emails.slice(lo, hi + 1).map(rowKey);
        }
        if (next) return withPicked(prev, ids, listed);
        const out = new Set(prev);
        for (const id of ids) out.delete(id);
        return out;
      });
      lastPicked.current = threadId;
    },
    [emails, rowKey, full, listed],
  );

  const toggleAll = React.useCallback(() => {
    if (allSelected) {
      setPicked(new Set<string>());
      setEverything(null);
    } else if (full) {
      selectionFull();
      return;
    } else {
      setPicked((prev) => withPicked(prev, emails.map(rowKey), listed));
    }
    setTickedAll(!allSelected);
    lastPicked.current = null;
  }, [allSelected, emails, rowKey, full, listed]);

  // A search or filter change keeps the previous rows on screen while
  // the new ones load (placeholderData). That is the moment to show progress:
  // a bar along the top and the stale rows dimmed. Background refetches from
  // realtime events do not qualify, so nothing flickers while reading. The
  // bar waits 150ms so a fast response never shows it at all.
  const stale = (q.isPlaceholderData && q.isFetching) ||
    (draftsFolder && agent.isPlaceholderData && agent.isFetching);
  const showProgress = useDelayed(stale, 150);
  const firstLoad = (q.isPending || q.isPlaceholderData ||
    (draftsFolder && (agent.isPending || agent.isPlaceholderData))) && emails.length === 0;
  const failedQuery = q.isError && !q.isFetchNextPageError ? q :
    draftsFolder && agent.isError && !agent.isFetchNextPageError ? agent : undefined;

  // Where this exact list was left. Opening a thread keeps the page mounted
  // (see the route's stableParams in main.tsx), so this covers what that
  // cannot: leaving the inbox and coming back, and the mobile pane, which the
  // browser scrolls to the top while it is display:none.
  useScrollMemory(listRef, listKey);

  // Rows fold and fade only for changes within one result set (a filed
  // conversation, a new arrival). A whole new set, after a scope or filter
  // change, lands in one go: the row container is keyed on the query whose
  // data is on screen, which lags the request key for as long as the previous
  // rows are standing in, so the swap remounts rather than animates.
  const shownKey = React.useRef(listKey);
  if (!q.isPlaceholderData && (!draftsFolder || !agent.isPlaceholderData)) shownKey.current = listKey;

  // Infinite scroll: reaching the end of the list loads the next page instead
  // of asking for a click. The button below stays as the manual fallback, and
  // isFetching is a dependency so a page landing re-arms the observer:
  // a sentinel still on screen keeps pulling instead of stalling one page in.
  // Page agent drafts first, using the same bounded scroll and retry behavior as mailbox drafts.
  const nextQuery = draftsFolder && agent.hasNextPage &&
    (!agent.isFetchNextPageError || !q.hasNextPage) ? agent : q;
  const { isFetching, isFetchingNextPage, isFetchNextPageError, fetchNextPage } = nextQuery;
  // Filing a selection can empty the list while more is on the server. Paging
  // waits for the answer and the refetch behind it: a page asked for now would
  // be replaced by that refetch, and asking would cancel it.
  // Filing that keeps the rows here, such as archiving in All mail, holds nothing up.
  const inFlight = useFilingsInFlight();
  const filings = React.useMemo(() => inFlight.filter((f) => leavesList(merged, f.kind)), [inFlight, merged]);
  const filing = filings.length > 0;
  // A row filed on its own leaves a whole-view selection too, or the next bulk action would take it along.
  React.useEffect(() => {
    if (!everything || filings.length === 0) return;
    setPicked((prev) => {
      const next = new Set([...prev].filter((id) => !filings.some((f) => f.threadIds.has(id))));
      return next.size === prev.size ? prev : next;
    });
  }, [everything, filings]);
  const refilling = emails.length === 0 && (filing || isFetching);
  // Paging waits for it, so the end of the list says what is happening.
  const bulkFiling = filings.find((f) => f.threadIds.size > PAGE_SIZE);
  // Filing most of the loaded rows would empty the list, so the page that
  // replaces them is read with the first tick (see nextPage.ts).
  const cursor = emptyScope || q.isPlaceholderData ? null : nextCursor(q.data);
  const readAhead = !!cursor && selecting;
  const hasNextPage = q.hasNextPage || (draftsFolder && agent.hasNextPage);
  React.useEffect(() => {
    const root = listRef.current;
    // A page that failed stays failed until the user asks again; re-arming on
    // an on-screen sentinel would retry it on a loop.
    if (!sentinel || !root || !hasNextPage || isFetchNextPageError || filing || isFetching) return;
    if (typeof IntersectionObserver === "undefined") return;
    const io = new IntersectionObserver(
      (entries) => {
        if (entries.some((e) => e.isIntersecting)) void fetchNextPage();
      },
      { root, rootMargin: "400px 0px" },
    );
    io.observe(sentinel);
    return () => io.disconnect();
  }, [
    sentinel,
    hasNextPage,
    isFetching,
    isFetchNextPageError,
    fetchNextPage,
    filing,
  ]);

  // Group in server order so both sort directions keep the same local-day boundaries.
  const items = React.useMemo(() => {
    const today = startOfDay(new Date());
    const yesterday = subDays(today, 1);
    const weekStart = subDays(today, 6);
    function bucketFor(d: Date): Bucket {
      if (d >= today) return "today";
      if (d >= yesterday) return "yesterday";
      if (d >= weekStart) return "week";
      return "earlier";
    }
    const out: ListItem[] = [];
    let last: Bucket | null = null;
    for (const e of emails) {
      const b = agentKeys.has(rowKey(e)) ? "agent" : bucketFor(new Date(e.internal_date));
      if (b !== last) out.push({ kind: "header", key: `bucket:${b}`, bucket: b });
      last = b;
      out.push({ kind: "row", key: rowKey(e), bucket: b, row: e });
    }
    return out;
  }, [emails, rowKey, agentKeys]);

  // Only entries near the viewport are mounted. One that leaves the data while
  // mounted is kept in place until its exit ends; one scrolled away just goes.
  // A new result set remounts the rows, so nothing in it counts as kept.
  const itemSig = React.useMemo(() => items.map((i) => i.key).join("\n"), [items]);
  const resultSet = shownKey.current;
  const mountedKeys = React.useRef<ReadonlySet<string>>(new Set());
  const played = React.useRef(new Set<string>());
  const [shown, setShown] = React.useState<{
    sig: string;
    set: string;
    items: ListItem[];
    prev: ReadonlySet<string>;
    leaving: ReadonlyMap<string, { item: ListItem; after: string | null }>;
  }>(() => ({ sig: "", set: resultSet, items: [], prev: new Set<string>(), leaving: new Map() }));
  if (shown.sig !== itemSig || shown.set !== resultSet) {
    const sameSet = shown.set === resultSet;
    const now = new Set(items.map((i) => i.key));
    const leaving = new Map(sameSet ? shown.leaving : []);
    for (const k of now) leaving.delete(k);
    if (sameSet) {
      const going = shown.items.filter((it) => !now.has(it.key) && mountedKeys.current.has(it.key));
      // A bulk change lands in one step, headers included.
      if (going.filter((it) => it.kind === "row").length > MAX_ANIMATED_ROWS) {
        leaving.clear();
      } else {
        const goingKeys = new Set(going.map((it) => it.key));
        let anchor: string | null = null;
        for (const it of shown.items) {
          if (now.has(it.key)) anchor = it.key;
          else if (goingKeys.has(it.key) && !leaving.has(it.key)) leaving.set(it.key, { item: it, after: anchor });
        }
      }
    } else {
      played.current = new Set();
    }
    setShown({
      sig: itemSig,
      set: resultSet,
      items,
      prev: new Set(sameSet ? shown.items.map((i) => i.key) : []),
      leaving,
    });
  }
  const finishLeaving = React.useCallback((key: string) => {
    setShown((s) => {
      if (!s.leaving.has(key)) return s;
      const leaving = new Map(s.leaving);
      leaving.delete(key);
      return { ...s, leaving };
    });
  }, []);
  // A leaving entry scrolled away mid-exit never reports back; every exit is well under this.
  React.useEffect(() => {
    if (shown.leaving.size === 0) return;
    const keys = [...shown.leaving.keys()];
    const t = window.setTimeout(() => keys.forEach(finishLeaving), 1500);
    return () => window.clearTimeout(t);
  }, [shown.leaving, finishLeaving]);

  // Every row was replaced at once, so reading starts again from the top.
  React.useLayoutEffect(() => {
    const rows = shown.items.filter((i) => i.kind === "row");
    const hadRows = [...shown.prev].some((k) => !k.startsWith("bucket:"));
    if (hadRows && rows.length > 0 && !rows.some((i) => shown.prev.has(i.key)) && listRef.current) listRef.current.scrollTop = 0;
  }, [shown.items, shown.prev]);

  const display = React.useMemo<ShownItem[]>(() => {
    if (shown.leaving.size === 0) return items;
    const after = new Map<string | null, ShownItem[]>();
    for (const { item, after: anchor } of shown.leaving.values()) {
      const list = after.get(anchor) ?? [];
      list.push({ ...item, leaving: true });
      after.set(anchor, list);
    }
    const out: ShownItem[] = [...(after.get(null) ?? [])];
    for (const it of items) {
      out.push(it);
      const tail = after.get(it.key);
      if (tail) out.push(...tail);
    }
    return out;
  }, [items, shown.leaving]);

  // The entries that grow into place: a few inserted above rows already on
  // screen (an arrival, an Undo). Rows added below them (a page, a refill) and
  // a bulk return take their full height at once, so nothing already handled
  // seems to fade back in and the infinite-scroll sentinel is pushed out of
  // range immediately instead of chaining every page in behind them.
  const arrivals = React.useMemo(() => {
    const keys = itemSig ? itemSig.split("\n") : [];
    let lastKept = -1;
    keys.forEach((k, i) => {
      if (shown.prev.has(k)) lastKept = i;
    });
    const fresh = keys.filter((k, i) => i < lastKept && !shown.prev.has(k));
    return new Set(fresh.filter((k) => !k.startsWith("bucket:")).length > MAX_ANIMATED_ROWS ? [] : fresh);
  }, [itemSig, shown.prev]);

  // The rows start below whatever alerts sit above them in the scroll box.
  const agentPageAlert = draftsFolder && agent.isFetchNextPageError && nextQuery !== agent;
  const rowsRef = React.useRef<HTMLDivElement>(null);
  const [scrollMargin, setScrollMargin] = React.useState(0);
  React.useLayoutEffect(() => {
    setScrollMargin(rowsRef.current?.offsetTop ?? 0);
  }, [agentPageAlert, failedQuery, firstLoad]);
  const virtualizer = useVirtualizer({
    count: display.length,
    getScrollElement: () => listRef.current,
    estimateSize: (i) => (display[i]?.kind === "header" ? 28 : 72),
    getItemKey: (i) => display[i]?.key ?? i,
    overscan: 8,
    scrollMargin,
    // Rows on the first paint, before the box is measured.
    initialRect: { width: 0, height: 800 },
  });
  const virtualRows = virtualizer.getVirtualItems();
  const displayRef = React.useRef(display);
  React.useLayoutEffect(() => {
    displayRef.current = display;
    const keys = new Set<string>();
    for (const v of virtualRows) {
      const it = display[v.index];
      if (it) keys.add(it.key);
    }
    mountedKeys.current = keys;
    for (const k of keys) played.current.add(k);
  });
  const padTop = virtualRows.length ? virtualRows[0].start - scrollMargin : 0;
  const padBottom = virtualRows.length
    ? Math.max(0, virtualizer.getTotalSize() - (virtualRows[virtualRows.length - 1].end - scrollMargin))
    : 0;
  // The bucket stays pinned while its own header is scrolled away and unmounted.
  const scrollOffset = virtualizer.scrollOffset ?? 0;
  const topRow = scrollOffset > scrollMargin ? virtualRows.find((v) => v.end > scrollOffset + 1) : undefined;
  const pinnedBucket = topRow ? display[topRow.index]?.bucket : undefined;

  // Keyboard navigation. We work off `emails` (flat order) so j/k moves across
  // bucket boundaries naturally. The keys themselves live in the global
  // registry (useKeyboardShortcuts); this only says what they mean here, so the
  // `?` modal and the dispatcher cannot disagree about whether they work.
  const selectRow = React.useCallback(
    (row: (typeof emails)[number] | undefined) => {
      if (!row) return;
      const id = row.thread_id || row.id;
      setSelectedThreadId(id);
      setSelectedAccountId(row.email_id ?? null);
      // Bring the newly selected row into view; it may not be mounted yet.
      const index = displayRef.current.findIndex((i) => i.key === id);
      if (index >= 0) virtualizer.scrollToIndex(index, { align: "auto" });
    },
    [setSelectedThreadId, setSelectedAccountId, virtualizer],
  );

  const currentIndex = React.useCallback(
    () =>
      selectedThreadId
        ? emails.findIndex((row) => (row.thread_id || row.id) === selectedThreadId)
        : -1,
    [emails, selectedThreadId],
  );

  useShortcutActions(
    {
      listMove: (delta) => {
        if (emails.length === 0) return;
        const from = currentIndex();
        // Nothing selected yet: j takes the top of the list and k the bottom.
        // Treating "no selection" as index 0 made the first j skip the row the
        // user was already looking at.
        if (from < 0) {
          selectRow(delta > 0 ? emails[0] : emails[emails.length - 1]);
          return;
        }
        selectRow(
          emails[Math.max(0, Math.min(emails.length - 1, from + delta))],
        );
      },
      listEdge: (edge) =>
        selectRow(edge === "first" ? emails[0] : emails[emails.length - 1]),
      listOpen: () => {
        // A row is opened by selecting it; Enter is only meaningful before
        // anything is selected, where it takes the top of the list.
        if (currentIndex() < 0) selectRow(emails[0]);
      },
      listDeselect: () => {
        // The ticks are the innermost thing Escape can clear: taking the open
        // conversation away first would leave a selection bar with no obvious
        // way to dismiss it.
        if (selecting) {
          clearSelection();
          return;
        }
        if (!selectedThreadId) return;
        setSelectedThreadId(null);
        setSelectedAccountId(null);
      },
      listToggleSelect: () => {
        if (readOnly) return;
        const row = emails[currentIndex()];
        if (!row) return;
        const id = rowKey(row);
        toggleSelect(id, !picked.has(id), false);
      },
      listArchive: () => {
        if (readOnly) return;
        // The ticked rows when there are any, otherwise the focused one.
        const target = selectedIds.length > 0 ? selectedIds : [];
        if (target.length === 0) {
          const row = emails[currentIndex()];
          if (!row) return;
          void actions.file([rowKey(row)], "archive");
          return;
        }
        clearSelection();
        void actions.file(target, "archive");
      },
      focusSearch: () => searchRef.current?.focus(),
    },
    // The filter popover owns the keyboard while it is open.
    { suspended: filtersOpen },
  );

  const filtering = activeFilters > 0 || !!search.trim();
  const rowScope = scopeKey.startsWith("folder:")
    ? scopeKey.slice("folder:".length)
    : scopeKey;

  return (
    <div className="relative flex flex-col h-full bg-white">
      <ProgressBar active={showProgress} />
      {readAhead && <NextPageReader params={merged} cursor={cursor} />}
      <div className="h-11 pl-3 pr-2 shrink-0 flex items-center gap-1.5">
        {onOpenScopeSheet && (
          <button
            type="button"
            onClick={onOpenScopeSheet}
            aria-label="Switch view"
            className="lg:hidden size-7 -ml-1 rounded-md text-slate-500 hover:text-slate-900 hover:bg-slate-100 inline-flex items-center justify-center transition-colors shrink-0"
          >
            <PanelLeftIcon className="w-4 h-4" />
          </button>
        )}
        <h1 title={scopeLabel} className="text-[13.5px] font-semibold text-slate-900 truncate min-w-0">
          {scopeLabel}
        </h1>
        {totalShown > 0 && (
          <span
            className={cn(
              "tabular-nums text-[11.5px] shrink-0 transition-opacity",
              stale ? "text-slate-300" : "text-slate-400",
            )}
          >
            {totalShown}
            {hasNextPage ? "+" : ""}
          </span>
        )}
        <span className="flex-1" />
        {/* Select is the touch entry point into multi-select; on a pointer
            device hovering a row already shows its box, but the control is
            kept everywhere so the feature is discoverable at all. */}
        {selecting ? (
          <span className="inline-flex items-center shrink-0">
            <label className="h-7 px-2 rounded-md inline-flex items-center gap-1.5 text-[11.5px] text-slate-600 hover:bg-slate-100 cursor-pointer transition-colors">
              <Checkbox
                checked={allSelected}
                onChange={toggleAll}
                aria-label={allSelected ? "Deselect all" : "Select all loaded"}
              />
              All
            </label>
            {/* The way out on a phone, where there is no Escape. */}
            <button
              type="button"
              onClick={clearSelection}
              aria-label="Cancel selection"
              title="Cancel selection (Esc)"
              className="h-7 w-7 rounded-md inline-flex items-center justify-center text-slate-400 hover:text-slate-900 hover:bg-slate-100 transition-colors"
            >
              <XIcon className="w-3.5 h-3.5" />
            </button>
          </span>
        ) : readOnly ? null : (
          <button
            type="button"
            onClick={() => setSelectMode(true)}
            className="h-7 px-2 rounded-md text-[11.5px] text-slate-500 hover:text-slate-900 hover:bg-slate-100 transition-colors shrink-0"
          >
            Select
          </button>
        )}
        <UniboxFilterButton
          campaignNames={campaignNames}
          params={params}
          base={baseParams}
          setParams={setParams}
          open={filtersOpen}
          onOpenChange={setFiltersOpen}
        />
        {!readOnly && <ComposeButton />}
      </div>

      <div className="px-3 pb-2 shrink-0 border-b border-slate-200">
        <div className="h-8 px-2.5 rounded-md bg-slate-100/80 flex items-center gap-2 focus-within:bg-white focus-within:ring-1 focus-within:ring-sky-300 transition-[background-color,box-shadow]">
          <SearchIcon className="w-3.5 h-3.5 text-slate-400 shrink-0" />
          <input
            ref={searchRef}
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            // Escape gives the keyboard back to the list instead of bubbling up
            // to the global dispatcher, which ignores keys typed into an input.
            onKeyDown={(e) => {
              if (e.key === "Escape") e.currentTarget.blur();
            }}
            // The box searches people, subject and message body, and naming
            // that is the difference between it looking broken and looking
            // useful: nobody tries an address in a box labelled "Search inbox".
            placeholder={`Search ${scopeLabel.toLowerCase()}: name, address, or any word`}
            title={'Searches the sender, recipients, subject and message body. "quoted phrases", OR and -exclude work.'}
            className="flex-1 min-w-0 h-full bg-transparent text-[12.5px] text-slate-900 placeholder:text-slate-400 outline-none"
          />
          {search ? (
            <button
              type="button"
              onClick={() => setSearch("")}
              className="text-[11px] text-slate-400 hover:text-slate-700 shrink-0"
            >
              Clear
            </button>
          ) : (
            <kbd className="hidden md:inline-flex h-4 px-1 items-center rounded border border-slate-200 bg-white text-[10px] text-slate-400 font-mono shrink-0">
              /
            </kbd>
          )}
        </div>
        {canWaitOnMe && !search.trim() && !params.from?.trim() && (
          <label className="mt-2 flex w-fit cursor-pointer items-center gap-1.5 text-[11.5px] text-slate-600 hover:text-slate-900">
            <Checkbox checked={waitingOnMe} onChange={(e) => setWaitingOnMe(e.target.checked)} />
            Hide threads where we sent the last message
          </label>
        )}
        <UniboxFilterChips
          campaignNames={campaignNames}
          params={params}
          base={baseParams}
          setParams={setParams}
          onOpen={() => setFiltersOpen(true)}
        />
      </div>

      {selectedIds.length > 0 && (everything || ((tickedAll || allSelected) && hasNextPage)) && (
        <SelectAllBar
          lists={draftsFolder ? [agentParams, merged] : [merged]}
          count={selectedIds.length}
          everything={everything}
          where={filtering || merged.waitingOnMe ? "matching your filters" : `in ${scopeLabel}`}
          onSelectAll={(ids, capped) => {
            setPicked(new Set(ids));
            setEverything({ listKey, total: ids.length, capped });
            lastPicked.current = null;
          }}
          onClear={clearSelection}
        />
      )}

      <div
        ref={listRef}
        className={cn(
          // The x clip keeps a row sliding out from drawing a scrollbar.
          "relative flex-1 overflow-y-auto overflow-x-hidden transition-opacity duration-200",
          stale && emails.length > 0 && "opacity-50",
        )}
        aria-busy={stale || undefined}
      >
        {firstLoad ? (
          <SkeletonRows />
        ) : failedQuery && emails.length === 0 ? (
          <div className="px-5 py-12 text-center">
            <p className="text-[12.5px] text-slate-900 font-medium mb-1">
              Couldn't load inbox
            </p>
            <p className="text-[11.5px] text-slate-500 mb-3">
              {failedQuery.error?.message ?? "Request failed"}
            </p>
            <button
              type="button"
              onClick={() => failedQuery.refetch()}
              className="h-7 px-2.5 rounded-md bg-slate-900 hover:bg-slate-800 text-white text-[12px] font-medium transition-colors"
            >
              Try again
            </button>
          </div>
        ) : (
          <React.Fragment key={shownKey.current}>
            {agentPageAlert && (
              <div role="alert" className="px-4 py-3 text-[12px] text-rose-600">
                Couldn't load more agent drafts.{" "}
                <button type="button" onClick={() => agent.fetchNextPage()} className="underline">
                  Retry agent drafts
                </button>
              </div>
            )}
            {failedQuery && (
              <div role="alert" className="px-4 py-3 text-[12px] text-rose-600">
                Some conversations couldn't load.{" "}
                <button type="button" onClick={() => failedQuery.refetch()} className="underline">
                  Try again
                </button>
              </div>
            )}
            {pinnedBucket && (
              <div aria-hidden className="sticky top-0 z-10 -mb-7 px-4 h-7 bg-white/95 backdrop-blur-sm flex items-center">
                <span className="text-[10.5px] uppercase tracking-[0.12em] text-slate-400 font-medium">
                  {BUCKET_LABELS[pinnedBucket]}
                </span>
              </div>
            )}
            <div ref={rowsRef} style={{ paddingTop: padTop, paddingBottom: padBottom }}>
              {virtualRows.map((v) => {
                const item = display[v.index];
                if (!item) return null;
                return (
                  <VirtualSlot
                    key={item.key}
                    index={v.index}
                    measure={virtualizer.measureElement}
                    present={!item.leaving}
                    appear={arrivals.has(item.key) && !played.current.has(item.key)}
                    onExitComplete={() => finishLeaving(item.key)}
                  >
                    {item.kind === "header" ? (
                      <motion.div
                        key={item.key}
                        initial={{ opacity: 0 }}
                        animate={{ opacity: 1, height: 28, transition: { duration: 0.2 } }}
                        // Leaves after the rows under it have slid away.
                        exit={{ opacity: 0, height: 0, transition: { duration: 0.2, delay: 0.24 } }}
                        className="px-4 h-7 bg-white flex items-center overflow-hidden"
                      >
                        <span className="text-[10.5px] uppercase tracking-[0.12em] text-slate-400 font-medium">
                          {BUCKET_LABELS[item.bucket]}
                        </span>
                      </motion.div>
                    ) : (
                      <AnimatedRow
                        key={item.key}
                        motionKey={item.key}
                        custom={{ id: item.key }}
                      >
                        <ConversationItem
                          campaignName={item.row.campaign_id ? campaignNames?.get(item.row.campaign_id) : undefined}
                          // The row's actions read the scope: Archive and Trash
                          // offer the way back rather than the way out.
                          scope={rowScope}
                          selected={picked.has(item.key)}
                          selecting={selecting}
                          onToggleSelect={toggleSelect}
                          // Only ticked rows get it, so a change in the selection
                          // re-renders those and not the whole list.
                          selection={
                            picked.has(item.key) && selectedIds.length > 1
                              ? selectedIds
                              : undefined
                          }
                          everything={!!everything}
                          onSelectionDone={clearSelection}
                          actions={actions}
                          email={{
                            id: item.row.id,
                            from: item.row.from_addr?.[0] ?? "",
                            to: item.row.to_addr?.[0] ?? "",
                            subject: item.row.subject,
                            snippet: item.row.snippet,
                            date: new Date(item.row.internal_date),
                            // Bold the whole conversation when any message in
                            // the thread is unread.
                            is_seen: !item.row.has_unread,
                            thread_id: item.row.thread_id,
                            account_id: item.row.email_id,
                            message_count: item.row.message_count,
                            labels: item.row.labels,
                          }}
                        />
                      </AnimatedRow>
                    )}
                  </VirtualSlot>
                );
              })}
            </div>
            {/* Mounted beside the rows rather than instead of them, so the last
                ones can still animate out when an action empties the list. It
                waits for them before it appears. */}
            <AnimatePresence>
              {emails.length === 0 && !hasNextPage && !failedQuery && !bulkFiling && (
                <motion.div
                  key="empty"
                  initial={{ opacity: 0, y: 6 }}
                  animate={{ opacity: 1, y: 0, transition: { duration: 0.28, delay: 0.3, ease: [0.16, 1, 0.3, 1] } }}
                  exit={{ opacity: 0, transition: { duration: 0.1 } }}
                >
                  <EmptyState
                    caughtUp={!filtering && CAUGHT_UP_SCOPES.has(scopeKey)}
                    filtering={filtering}
                    search={search}
                    scopeLabel={scopeLabel}
                    onSearchAllMail={onSearchAllMail}
                  />
                </motion.div>
              )}
            </AnimatePresence>
            {bulkFiling && <BulkFiling filing={bulkFiling} empty={emails.length === 0} />}
            {hasNextPage && !bulkFiling && (
              <div ref={setSentinel}>
                {isFetchingNextPage || refilling ? (
                  // The next page looks like rows before it is rows.
                  <SkeletonRows count={emails.length === 0 ? 8 : 3} />
                ) : (
                  <div className="px-3 py-3 flex flex-col items-center gap-1.5">
                    {isFetchNextPageError && (
                      <span className="text-[11.5px] text-rose-600">
                        Couldn't load more conversations
                      </span>
                    )}
                    <button
                      onClick={() => fetchNextPage()}
                      className="h-7 px-3 rounded-md border border-slate-200 hover:border-slate-300 text-[12px] text-slate-700 hover:text-slate-900 inline-flex items-center gap-1.5 transition-colors"
                    >
                      {isFetchNextPageError ? "Try again" : "Load more"}
                    </button>
                  </div>
                )}
              </div>
            )}
          </React.Fragment>
        )}
      </div>

      <AnimatePresence>
        {selectedIds.length > 0 && (
          <SelectionBar
            key="selection"
            threadIds={selectedIds}
            everything={!!everything}
            actions={actions}
            scope={rowScope}
            onClear={clearSelection}
          />
        )}
      </AnimatePresence>
    </div>
  );
}

const FILING_COPY: Record<RowExitKind, string> = {
  archive: "Archiving",
  trash: "Moving to Trash:",
  inbox: "Moving to Inbox:",
  snooze: "Snoozing",
};

/** Reads the next page while mounted. */
function NextPageReader({ params, cursor }: { params: UniboxSearchParams; cursor: string }) {
  useQuery(nextPageQuery(params, cursor));
  return null;
}

// The end of a list while a selection of several requests leaves it.
function BulkFiling({ filing, empty }: { filing: Filing; empty: boolean }) {
  return (
    <div role="status" className={cn("px-5 flex items-center justify-center gap-2 text-[12.5px] text-slate-600", empty ? "py-16" : "py-4")}>
      <Loader2Icon className="w-3.5 h-3.5 animate-spin text-slate-400" />
      {FILING_COPY[filing.kind]} {filing.threadIds.size.toLocaleString()} conversations…
    </div>
  );
}

function EmptyState({
  caughtUp,
  filtering,
  search,
  scopeLabel,
  onSearchAllMail,
}: {
  caughtUp: boolean;
  filtering: boolean;
  search: string;
  scopeLabel: string;
  onSearchAllMail?: () => void;
}) {
  if (caughtUp) {
    return (
      <div className="px-5 py-16 text-center">
        <motion.div
          initial={{ scale: 0.6, opacity: 0 }}
          animate={{ scale: 1, opacity: 1 }}
          transition={{ type: "spring", stiffness: 380, damping: 22, delay: 0.36 }}
          className="mx-auto mb-3 size-9 rounded-full bg-emerald-50 text-emerald-600 inline-flex items-center justify-center"
        >
          <CheckIcon className="w-4 h-4" strokeWidth={2.25} />
        </motion.div>
        <p className="text-[12.5px] text-slate-700 font-medium mb-1">
          All caught up
        </p>
        <p className="text-[11.5px] text-slate-400 max-w-[32ch] mx-auto leading-relaxed">
          New mail shows up here as it arrives.
        </p>
      </div>
    );
  }
  return (
    <div className="px-5 py-16 text-center">
      <p className="text-[12.5px] text-slate-700 font-medium mb-1">
        {filtering ? "No matches" : "Nothing here"}
      </p>
      <p className="text-[11.5px] text-slate-400 max-w-[32ch] mx-auto leading-relaxed">
        {filtering
          ? search.trim()
            ? `Nothing in ${scopeLabel.toLowerCase()} matches "${search.trim()}". The search covers names, addresses, subjects and message bodies.`
            : "Try a different search or clear the filters."
          : "New mail shows up here as it arrives."}
      </p>
      {/* The commonest reason a search finds nothing is that the thing is
          filed somewhere else. Offer the wider search rather than quietly
          overriding the scope the reader chose. */}
      {filtering && search.trim() && onSearchAllMail && (
        <button
          type="button"
          onClick={onSearchAllMail}
          className="mt-3 h-7 px-2.5 rounded-md bg-slate-900 hover:bg-slate-800 text-white text-[11.5px] font-medium inline-flex items-center gap-1.5 transition-colors"
        >
          <SearchIcon className="w-3 h-3" />
          Search all mail
        </button>
      )}
    </div>
  );
}

// True once `active` has held for `ms`, false again the moment it drops, so
// a state that resolves quickly never shows its indicator.
function useDelayed(active: boolean, ms: number): boolean {
  const [shown, setShown] = React.useState(false);
  React.useEffect(() => {
    if (!active) {
      setShown(false);
      return;
    }
    const t = window.setTimeout(() => setShown(true), ms);
    return () => window.clearTimeout(t);
  }, [active, ms]);
  return shown;
}

// A 2px indeterminate bar along the top edge of the column.
function ProgressBar({ active }: { active: boolean }) {
  return (
    <AnimatePresence>
      {active && (
        <motion.div
          key="progress"
          role="progressbar"
          aria-label="Loading conversations"
          initial={{ opacity: 0 }}
          animate={{ opacity: 1 }}
          exit={{ opacity: 0 }}
          transition={{ duration: 0.15 }}
          className="pointer-events-none absolute inset-x-0 top-0 z-20 h-0.5 overflow-hidden bg-sky-100"
        >
          <motion.div
            className="h-full w-1/3 rounded-full bg-sky-500"
            animate={{ x: ["-100%", "300%"] }}
            transition={{ duration: 1.1, ease: "easeInOut", repeat: Infinity }}
          />
        </motion.div>
      )}
    </AnimatePresence>
  );
}

function SkeletonRows({ count = 8 }: { count?: number }) {
  // Same anatomy as a real row (gutter, three lines, time at the right) so
  // nothing shifts when the rows land. Widths vary per row so it reads as a
  // list rather than a pattern.
  const widths = [
    [30, 52, 64],
    [24, 44, 58],
    [34, 40, 66],
    [28, 56, 60],
    [22, 48, 62],
    [32, 42, 56],
    [26, 50, 64],
    [30, 46, 60],
  ];
  return (
    <div className="divide-y divide-slate-100" aria-hidden>
      {Array.from({ length: count }).map((_, i) => {
        const [a, b, c] = widths[i % widths.length];
        return (
          <div key={i} className="pl-5 pr-4 py-2.5 space-y-[7px]">
            <div className="flex items-center gap-2 h-[18px]">
              <div className="h-2.5 rounded bg-slate-100 animate-pulse" style={{ width: `${a}%` }} />
              <div className="ml-auto h-2.5 w-6 rounded bg-slate-100 animate-pulse" />
            </div>
            <div className="h-2.5 rounded bg-slate-100 animate-pulse" style={{ width: `${b}%` }} />
            <div className="h-2.5 rounded bg-slate-100/80 animate-pulse" style={{ width: `${c}%` }} />
          </div>
        );
      })}
    </div>
  );
}
