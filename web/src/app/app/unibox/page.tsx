// Unibox: three columns, nothing above them.
//
//   ┌──────────┬────────────────────────┬─────────────────────────┐
//   │  Scope   │ Conversation list      │ Thread (live fetch)     │
//   │  rail    │ (title, search, rows)  │ (deep-linkable URL)     │
//   │ (220px)  │  (drag-resizable)      │  flex-1                 │
//   └──────────┴────────────────────────┴─────────────────────────┘
//
// Every count in the rail comes from /unibox/overview in one round trip,
// so there is no metric strip: the numbers live where the clicks are.

import React from "react";
import { useNavigate, useParams } from "@tanstack/react-router";
import { useSearchParams } from "@/hooks/useSearchParams";
import { ChevronLeftIcon, InboxIcon } from "lucide-react";

import { ConversationList } from "@/components/app/unibox/ConversationList";
import { ScheduledList } from "@/components/app/unibox/ScheduledList";
import { ThreadView } from "@/components/app/unibox/ThreadView";
import { ScopeRail, scopeKey, type UniboxScope } from "@/components/app/unibox/ScopeRail";
import { viewById, viewCategoryIds } from "@/lib/unibox/views";
import { campaignIdsFromRef, campaignScopeParams, normalizeCampaignIds, NO_CAMPAIGN_PARAMS } from "@/lib/unibox/campaignScope";
import { ScopeSheet } from "@/components/app/unibox/ScopeSheet";
import useFeatureAccess from "@/hooks/useFeatureAccess";
import { LockedSurface } from "@/components/layout/LockedSurface";
import { NoAccess } from "@/components/layout/NoAccess";
import { usePermission } from "@/hooks/usePermission";
import {
  useAppStore,
  UNIBOX_LIST_DEFAULT_WIDTH,
  UNIBOX_LIST_MAX_WIDTH,
  UNIBOX_LIST_MIN_WIDTH,
  UNIBOX_RAIL_DEFAULT_WIDTH,
  UNIBOX_RAIL_MAX_WIDTH,
  UNIBOX_RAIL_MIN_WIDTH,
} from "@/stores";
import { uniboxListMaxWidth, uniboxThreadReserve } from "@/lib/uniboxLayout";
import { useResizablePane } from "@/hooks/useResizablePane";
import { useMediaQuery, LG_QUERY } from "@/hooks/useMediaQuery";
import useUniboxOverview from "@/lib/api/hooks/app/unibox/useUniboxOverview";
import useCampaigns from "@/lib/api/hooks/app/campaigns/useCampaigns";
import { cn } from "@/lib/utils";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";
import { useUniboxRailSync } from "@/hooks/useUniboxRailSync";
import useInboxBrowseState from "./useInboxBrowseState";
import { SocialConversationList } from "@/components/app/unibox/social/SocialConversationList";
import { SocialThreadView } from "@/components/app/unibox/social/SocialThreadView";
import { useSocialUnibox } from "@/lib/api/hooks/app/social/useSocial";

function startOfToday(): Date {
  const d = new Date();
  d.setHours(0, 0, 0, 0);
  return d;
}

function startOfWeek(): Date {
  const d = startOfToday();
  d.setDate(d.getDate() - 6);
  return d;
}

export default function UniboxPage() {
  // The rail and its phone sheet both read the store this keeps in step with the account.
  useUniboxRailSync();
  const access = useFeatureAccess();
  const canAccess = usePermission("ACCESS_UNIBOX");
  const overview = useUniboxOverview();
  const routeParams = useParams({ strict: false });
  const [searchParams] = useSearchParams();
  const navigate = useNavigate();
  const [scopeSheetOpen, setScopeSheetOpen] = React.useState(false);
  const social = useSocialUnibox(overview.data?.social_unread);
  const socialRail = social.visible ? { unread: social.unread } : undefined;

  // ── Pane widths ────────────────────────────────────────────────
  // The list column is drag-resizable against the thread pane and the width is
  // persisted (warmbly-storage). Two separate bounds apply: the preference's
  // own 280-620 (clamped in the store) and what the viewport can actually give
  // it right now, measured below. The rendered width is the smaller of the two,
  // and that is the number ARIA reports, so the splitter never announces a
  // width the column does not have.
  const listWidth = useAppStore((s) => s.uniboxListWidth);
  const setListWidth = useAppStore((s) => s.setUniboxListWidth);
  const railWidth = useAppStore((s) => s.uniboxRailWidth);
  const setRailWidth = useAppStore((s) => s.setUniboxRailWidth);
  const contactRailOpen = useAppStore((s) => s.uniboxContactRailOpen);
  const isWide = useMediaQuery(LG_QUERY);
  const rowRef = React.useRef<HTMLDivElement>(null);
  const railRef = React.useRef<HTMLElement>(null);
  const listRef = React.useRef<HTMLDivElement>(null);
  const [maxWidth, setMaxWidth] = React.useState(UNIBOX_LIST_MAX_WIDTH);

  // ── URL state ──────────────────────────────────────────────────
  // Readable, path-based URLs: /app/unibox/<scope>[/<threadId>]. The scope is a
  // path segment (all, unread, today, week, awaiting, snoozed, scheduled, or a
  // mailbox/tag/category view); an open thread is the next segment; ref (the
  // opaque mailbox/tag/label id for those scopes) is the only query param left.
  // Accounts are no longer in the URL: the thread fetch scans every mailbox the
  // user owns, which is the right default for a unified inbox.
  const urlScope = routeParams.scope ?? "inbox";
  const urlThread = routeParams.threadId ?? null;
  const urlScopeRef = searchParams.get("ref");

  // The contact rail is a flex sibling inside the thread pane, so the thread's
  // reserve has to include it whenever it is actually showing.
  const threadReserve = uniboxThreadReserve(
    !!urlThread && isWide && contactRailOpen,
  );

  const measureMax = React.useCallback(() => {
    const row = rowRef.current;
    const list = listRef.current;
    if (!row || !list) return UNIBOX_LIST_MAX_WIDTH;
    return uniboxListMaxWidth({
      rowRight: row.getBoundingClientRect().right,
      listLeft: list.getBoundingClientRect().left,
      reservedForThread: threadReserve,
    });
  }, [threadReserve]);

  // Re-measure on any layout change, not just window resize: collapsing the app
  // nav or opening the contact rail moves the same edges.
  React.useLayoutEffect(() => {
    const row = rowRef.current;
    if (!row) return;
    const sync = () => setMaxWidth(measureMax());
    sync();
    const ro = new ResizeObserver(sync);
    ro.observe(row);
    // A rail drag moves the list's left edge without resizing the row.
    if (railRef.current) ro.observe(railRef.current);
    return () => ro.disconnect();
  }, [measureMax, railWidth]);

  const { width: renderedRailWidth, separatorProps: railSeparatorProps } = useResizablePane({
    value: railWidth,
    onChange: setRailWidth,
    min: UNIBOX_RAIL_MIN_WIDTH,
    max: UNIBOX_RAIL_MAX_WIDTH,
    defaultValue: UNIBOX_RAIL_DEFAULT_WIDTH,
    paneRef: railRef,
    cssVar: "--unibox-rail-w",
    label: "Resize the scope rail",
    controls: "unibox-scope-rail",
    valueText: (w) => `Scope rail ${w} pixels`,
  });

  // The splitter itself: pointer capture, the body lock, the window-splitter
  // keys and the ARIA bundle all live in the shared hook, which the assistant
  // panel's edge handle uses too.
  const { width: renderedWidth, separatorProps } = useResizablePane({
    value: listWidth,
    onChange: setListWidth,
    min: UNIBOX_LIST_MIN_WIDTH,
    max: maxWidth,
    defaultValue: UNIBOX_LIST_DEFAULT_WIDTH,
    measureMax,
    paneRef: listRef,
    cssVar: "--unibox-list-w",
    label: "Resize the conversation list",
    controls: "unibox-conversation-list",
    valueText: (w) => `Conversation list ${w} pixels`,
  });

  // goTo writes the URL by merging the requested changes over the current path
  // (an omitted field keeps its current value; pass null to clear).
  const goTo = React.useCallback(
    (next: { scope?: string; threadId?: string | null; ref?: string | null }) => {
      const scope = next.scope ?? urlScope;
      const threadId =
        next.threadId === undefined ? urlThread : next.threadId;
      const ref = next.ref === undefined ? urlScopeRef : next.ref;
      navigate({
        to: "/app/unibox/{-$scope}/{-$threadId}",
        params: { scope: scope || "all", threadId: threadId || undefined },
        search: { ref: ref || undefined },
        replace: true,
        resetScroll: false,
      });
    },
    [navigate, urlScope, urlThread, urlScopeRef],
  );

  // Keep the open thread in sync between the URL (deep-linkable) and the store
  // (set by row clicks + keyboard nav) through a single reconciler. Tracking
  // which side actually moved lets the two writers converge; two mutually
  // writing effects would instead swap the values every commit, remounting the
  // thread pane in a tight loop whenever the store and URL start out disagreeing
  // (a stale singleton thread id carried into a fresh /app/unibox/all session).
  const setSelectedThreadId = useAppStore((s) => s.setSelectedThreadId);
  const storeThread = useAppStore((s) => s.selectedThreadId);
  const lastUrlThread = React.useRef(urlThread);
  const lastStoreThread = React.useRef(storeThread);
  React.useEffect(() => {
    const urlMoved = urlThread !== lastUrlThread.current;
    const storeMoved = storeThread !== lastStoreThread.current;
    lastUrlThread.current = urlThread;
    lastStoreThread.current = storeThread;
    if (urlThread === storeThread) return;
    // The store wins only when it alone moved (a click / keypress); otherwise
    // the URL is the source of truth (deep link, back/forward, mount mismatch).
    if (storeMoved && !urlMoved) goTo({ threadId: storeThread });
    else setSelectedThreadId(urlThread);
  }, [urlThread, storeThread, setSelectedThreadId, goTo]);

  // ── Scope (derived from URL + ref) ─────────────────────────────
  const scope: UniboxScope = React.useMemo(() => {
    switch (urlScope) {
      case "unread":
        return { kind: "unread" };
      case "today":
        return { kind: "today" };
      case "week":
        return { kind: "week" };
      case "awaiting":
        return { kind: "awaiting" };
      case "agent_drafts":
        return { kind: "agent_drafts" };
      case "snoozed":
        return { kind: "snoozed" };
      case "scheduled":
        return { kind: "scheduled" };
      case "social":
        return { kind: "social" };
      case "inbox":
      case "sent":
      case "drafts":
      case "archive":
      case "spam":
      case "trash":
        // Folder scopes are direct URL segments: /app/unibox/spam.
        return { kind: "folder", folder: urlScope };
      case "mailbox":
        return urlScopeRef
          ? { kind: "mailbox", mailboxId: urlScopeRef }
          : { kind: "all" };
      case "tag":
        return urlScopeRef
          ? { kind: "tag", tagId: urlScopeRef }
          : { kind: "all" };
      case "category":
        return urlScopeRef
          ? { kind: "category", categoryId: urlScopeRef }
          : { kind: "all" };
      case "campaign": {
        const campaignIds = campaignIdsFromRef(urlScopeRef);
        return campaignIds.length ? { kind: "campaign", campaignIds } : { kind: "all" };
      }
      case "no_campaign":
        return { kind: "no_campaign" };
      case "view": {
        const v = viewById(urlScopeRef);
        return v ? { kind: "view", view: v.id } : { kind: "all" };
      }
      default:
        return { kind: "all" };
    }
  }, [urlScope, urlScopeRef]);

  // Switching scope closes the open conversation: it may not be in the new
  // list, and a reader showing a thread the list does not have reads as a
  // misfiled message.
  const setScope = React.useCallback(
    (s: UniboxScope) => {
      switch (s.kind) {
        case "folder":
          goTo({ scope: s.folder, ref: null, threadId: null });
          return;
        case "mailbox":
          goTo({ scope: "mailbox", ref: s.mailboxId, threadId: null });
          return;
        case "tag":
          goTo({ scope: "tag", ref: s.tagId, threadId: null });
          return;
        case "category":
          goTo({ scope: "category", ref: s.categoryId, threadId: null });
          return;
        case "campaign":
          goTo({ scope: "campaign", ref: normalizeCampaignIds(s.campaignIds).join(","), threadId: null });
          return;
        case "view":
          goTo({ scope: "view", ref: s.view, threadId: null });
          return;
        case "all":
          goTo({ scope: "all", ref: null, threadId: null });
          return;
        default:
          goTo({ scope: s.kind, ref: null, threadId: null });
      }
    },
    [goTo],
  );

  // The same as Escape on the list: the store moves, the reconciler above
  // clears the URL.
  const setSelectedAccountId = useAppStore((s) => s.setSelectedAccountId);
  const closeThread = React.useCallback(() => {
    setSelectedThreadId(null);
    setSelectedAccountId(null);
  }, [setSelectedThreadId, setSelectedAccountId]);

  // ── Scope → server search params ───────────────────────────────
  // Derived synchronously with restored user overrides, NOT in
  // an effect: an effect runs after paint, so on a reload of a scoped
  // URL the list would fire and render the default "all" query first,
  // then flash to the scoped one.
  // A premade view resolves to the workspace's label rows by slug, so the
  // filter is recomputed once the overview has loaded them.
  const viewCategoriesData = overview.data?.categories;
  const paramsForScope = React.useCallback(
    (sortBy: UniboxSearchParams["sortBy"]): UniboxSearchParams => {
      const next: UniboxSearchParams = { sortBy: sortBy ?? "newest" };
      switch (scope.kind) {
        case "unread":
          next.unseen = true;
          next.automated = false;
          break;
        case "today":
          next.since = startOfToday();
          next.automated = false;
          break;
        case "week":
          next.since = startOfWeek();
          next.automated = false;
          break;
        case "awaiting":
          next.awaitingReply = true;
          break;
        case "agent_drafts":
          next.agentDrafts = true;
          break;
        case "snoozed":
          next.snoozed = true;
          break;
        case "folder":
          next.folder = scope.folder;
          // Mail nobody wrote lives in the Automated view, not the Inbox.
          if (scope.folder === "inbox") next.automated = false;
          break;
        case "mailbox":
          next.accountIds = [scope.mailboxId];
          next.automated = false;
          break;
        case "tag":
          // The server resolves the tag to its mailboxes (tag_ids).
          next.tagId = scope.tagId;
          next.automated = false;
          break;
        case "category":
          // Conversation-label scope resolves to a server-side
          // category filter (category_ids); no client resolution
          // needed since labels live on the thread, not the
          // mailbox.
          next.categoryIds = [scope.categoryId];
          break;
        case "campaign":
          Object.assign(next, campaignScopeParams(scope.campaignIds));
          break;
        case "no_campaign":
          Object.assign(next, NO_CAMPAIGN_PARAMS);
          break;
        case "all":
          // All mail is the one view a filed conversation stays in, so
          // Archive means "out of the way", not "gone". Every other scope
          // leaves it out, which is what makes the button do something.
          next.includeArchived = true;
          break;
        case "view": {
          // A premade view is a set of automatic labels, resolved to the
          // workspace's category rows by slug.
          const v = viewById(scope.view);
          if (v?.automated) {
            next.automated = true;
          } else {
            next.categoryIds = v ? viewCategoryIds(v, viewCategoriesData) : [];
            next.automated = false;
          }
          break;
        }
        default:
          break;
      }
      return next;
    },
    [scope, viewCategoriesData],
  );
  const scopeBase = React.useMemo(() => paramsForScope("newest"), [paramsForScope]);
  const canViewCampaigns = usePermission("VIEW_CAMPAIGNS");
  const showCampaigns = canAccess && access.hasInbox && canViewCampaigns && scope.kind !== "social" && scope.kind !== "scheduled";
  // The rail lists campaigns in every scope, unlike the list's own filter.
  const railCampaignsOn = canAccess && access.hasInbox && canViewCampaigns;
  const { campaigns } = useCampaigns({ query: "", folder: "", enabled: railCampaignsOn });
  const campaignNames = React.useMemo(
    () => showCampaigns ? new Map(campaigns.map((c) => [c.id, c.name])) : undefined,
    [campaigns, showCampaigns],
  );
  const { params, baseParams, setParams, search, setSearch, keepSearch } =
    useInboxBrowseState(scopeKey(scope), scopeBase, canViewCampaigns);

  // ── Scope label for header chip ────────────────────────────────
  const overviewData = overview.data;
  const scopeLabel = React.useMemo(() => {
    switch (scope.kind) {
      case "unread":
        return "Unread";
      case "today":
        return "Today";
      case "week":
        return "This week";
      case "awaiting":
        return "Awaiting reply";
      case "agent_drafts":
        return "Agent drafts";
      case "snoozed":
        return "Snoozed";
      case "scheduled":
        return "Scheduled";
      case "social":
        return "Social";
      case "folder":
        return scope.folder.charAt(0).toUpperCase() + scope.folder.slice(1);
      case "mailbox": {
        const m = overviewData?.mailboxes.find((x) => x.id === scope.mailboxId);
        return m ? m.email : "Mailbox";
      }
      case "tag": {
        const t = overviewData?.tags.find((x) => x.id === scope.tagId);
        return t ? t.title : "Tag";
      }
      case "category": {
        const c = overviewData?.categories?.find(
          (x) => x.id === scope.categoryId,
        );
        return c ? c.title : "Label";
      }
      case "campaign":
        return scope.campaignIds.length === 1
          ? (campaignNames?.get(scope.campaignIds[0]) ?? "Campaign")
          : `${scope.campaignIds.length} campaigns`;
      case "no_campaign":
        return "Outside campaigns";
      case "view":
        return viewById(scope.view)?.label ?? "View";
      default:
        return "All mail";
    }
  }, [scope, overviewData, campaignNames]);

  if (!canAccess) {
    return <NoAccess feature="the unified inbox" permissionLabel="Use unified inbox" />;
  }

  return (
    <LockedSurface
      locked={!access.loading && !access.hasInbox}
      feature="Unified inbox"
      blurb="Read and reply to every inbound message across every connected mailbox from one place — searchable, filterable, with realtime updates."
      minPlan="starter"
      bullets={[
        "Inbox, unread, awaiting reply and snoozed views with live counts",
        "Per-mailbox, per-label and per-tag views in one rail",
        "Deep-linkable threads as a clean URL path",
        "Snooze any thread to clear it from the inbox until later",
      ]}
    >
      <div className="flex flex-col h-full bg-white">
        <ScopeSheet
          open={scopeSheetOpen}
          setOpen={setScopeSheetOpen}
          scope={scope}
          onChange={setScope}
          social={socialRail}
          campaigns={railCampaignsOn ? campaigns : undefined}
        />

        <div ref={rowRef} className="flex-1 min-h-0 flex">
          <aside
            ref={railRef}
            id="unibox-scope-rail"
            style={{ "--unibox-rail-w": `${renderedRailWidth}px` } as React.CSSProperties}
            className="hidden lg:flex w-[var(--unibox-rail-w)] shrink-0 h-full [&>nav]:border-r-0"
          >
            <ScopeRail
              scope={scope}
              onChange={setScope}
              social={socialRail}
              campaigns={railCampaignsOn ? campaigns : undefined}
            />
          </aside>

          <div
            {...railSeparatorProps}
            className="group hidden lg:flex w-1.5 shrink-0 cursor-col-resize items-stretch justify-center outline-none"
          >
            <span className="w-px bg-slate-200 transition-[background-color,width] group-hover:bg-sky-400 group-active:bg-sky-500 group-focus-visible:w-0.5 group-focus-visible:bg-sky-500" />
          </div>

          {scope.kind === "scheduled" ? (
            // Scheduled scope takes the full right side — a
            // queued send has no thread context to load.
            <div className="flex-1 min-w-0 flex flex-col overflow-hidden">
              <ScheduledList onOpenScopeSheet={() => setScopeSheetOpen(true)} />
            </div>
          ) : (
            <>
              <div
                ref={listRef}
                id="unibox-conversation-list"
                // The width only applies from md up; below it the list is the
                // whole screen and the thread replaces it. Already measured
                // against the viewport, so no CSS cap is needed on top.
                style={{ "--unibox-list-w": `${renderedWidth}px` } as React.CSSProperties}
                className={cn(
                  "w-full shrink-0 overflow-hidden flex-col md:w-[var(--unibox-list-w)]",
                  urlThread ? "hidden md:flex" : "flex",
                )}
              >
                {scope.kind === "social" ? (
                  <SocialConversationList
                    selectedId={urlThread}
                    onOpen={(id) => goTo({ threadId: id })}
                    onOpenScopeSheet={() => setScopeSheetOpen(true)}
                  />
                ) : (
                <ConversationList
                  scopeKey={scopeKey(scope)}
                  scopeLabel={scopeLabel}
                  campaignNames={campaignNames}
                  params={params}
                  baseParams={baseParams}
                  setParams={setParams}
                  search={search}
                  setSearch={setSearch}
                  onSearchAllMail={
                    scope.kind === "all"
                      ? undefined
                      : () => {
                          // Widening keeps the query; the reset below reads
                          // this flag on the scope change it causes. All mail
                          // holds the open conversation, so it stays open.
                          keepSearch.current = true;
                          goTo({ scope: "all", ref: null });
                        }
                  }
                  onOpenScopeSheet={() => setScopeSheetOpen(true)}
                />
                )}
              </div>

              {/* The divider IS the drag handle: a 6px column with the
                  hairline centred in it, so the grab area never overlaps
                  either pane's scrollbar. */}
              <div
                {...separatorProps}
                className="group hidden md:flex w-1.5 shrink-0 cursor-col-resize items-stretch justify-center outline-none"
              >
                {/* The hairline is the whole control, so focus has to thicken
                    and colour it: there is no outline to fall back on. */}
                <span className="w-px bg-slate-200 transition-[background-color,width] group-hover:bg-sky-400 group-active:bg-sky-500 group-focus-visible:w-0.5 group-focus-visible:bg-sky-500" />
              </div>

              <div
                className={cn(
                  "flex-1 min-w-0 overflow-hidden flex-col",
                  urlThread ? "flex" : "hidden md:flex",
                )}
              >
                {urlThread ? (
                  <>
                    <button
                      type="button"
                      onClick={closeThread}
                      className="md:hidden flex items-center gap-1 px-3 h-10 shrink-0 border-b border-slate-200 text-[12.5px] font-medium text-slate-600 hover:text-slate-900 active:bg-slate-50"
                    >
                      <ChevronLeftIcon className="w-4 h-4 shrink-0" />
                      <span className="truncate">{scopeLabel}</span>
                    </button>
                    <div className="flex-1 min-h-0 flex flex-col overflow-hidden">
                      {/* Keyed: the list is what has to survive a thread
                          change, the reader is what has to start clean, so a
                          half-typed reply never follows you to the next
                          conversation. */}
                      {scope.kind === "social" ? (
                        <SocialThreadView key={urlThread} conversationId={urlThread} onClose={closeThread} />
                      ) : (
                        <ThreadView key={urlThread} threadId={urlThread} onClose={closeThread} />
                      )}
                    </div>
                  </>
                ) : (
                  <div className="flex-1 flex items-center justify-center">
                    <div className="text-center px-5">
                      <InboxIcon className="w-5 h-5 text-slate-300 mx-auto mb-2.5" strokeWidth={1.5} />
                      <p className="text-[12.5px] font-medium text-slate-600">
                        No conversation open
                      </p>
                      <p className="text-[11.5px] text-slate-400 mt-1">
                        Pick one from the list, or press{" "}
                        <kbd className="inline-flex h-4 px-1 items-center rounded border border-slate-200 bg-slate-50 font-mono text-[10px] text-slate-500">j</kbd>
                      </p>
                    </div>
                  </div>
                )}
              </div>
            </>
          )}
        </div>
      </div>
    </LockedSurface>
  );
}
