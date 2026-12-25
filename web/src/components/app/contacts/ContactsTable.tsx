// Contacts browser — brae-density rewrite.
//
// Visible chrome: PageTopbar > StatStrip > SectionBar > scroll body.
// Body is a dense table where each row is h-11, hairline divider, hover
// row reveals quick actions. Selecting rows pops a footer action bar.
//
// Works in two contexts:
//   - /app/contacts → full standalone browser.
//   - /app/campaigns/[id]/leads → scoped to a single campaign; the
//     parent passes `current_campaign` and the topbar collapses to a
//     section header so it nests cleanly under the campaign view.

import { useQueryClient } from "@tanstack/react-query";
import React from "react";
import { useNavigate } from "@tanstack/react-router";
import { useSearchParams } from "@/hooks/useSearchParams";
import {
    AlertTriangleIcon,
    ArrowDownIcon,
    ArrowUpIcon,
    CableIcon,
    DatabaseZapIcon,
    CheckIcon,
    CornerUpLeftIcon,
    DownloadIcon,
    LayersIcon,
    Loader2Icon,
    MailOpenIcon,
    MoreHorizontalIcon,
    MousePointerClickIcon,
    PauseIcon,
    PlayIcon,
    PlusIcon,
    RefreshCcwIcon,
    ShieldCheckIcon,
    SheetIcon,
    SparklesIcon,
    TrashIcon,
    UploadIcon,
    UserMinusIcon,
    UserPlusIcon,
    UsersIcon,
    XIcon,
} from "lucide-react";

import { useConfirm } from "@/hooks/context/confirm";
import { usePermission, useWriteGuard } from "@/hooks/usePermission";
import { approveCampaignLeads } from "@/lib/api/client/app/campaigns/review";
import { refreshReview } from "@/lib/api/hooks/app/campaigns/useCampaignReview";
import useSearchContacts from "@/lib/api/hooks/app/contacts/useSearchContacts";
import type SearchContacts from "@/lib/api/models/app/contacts/SearchContacts";
import useDeleteContacts from "@/lib/api/hooks/app/contacts/useDeleteContacts";
import { useRequestContactVerification } from "@/lib/api/hooks/app/contacts/useContactVerification";
import { reverifyNotice } from "@/lib/api/client/app/contacts/verification";
import { useBatchResearch } from "@/lib/api/hooks/app/contacts/useContactResearch";
import useIntegrationConnections from "@/lib/api/hooks/app/integrations/useIntegrationConnections";
import { usePushContacts } from "@/lib/api/hooks/app/integrations/usePushContacts";
import { useStartApolloEnrichment } from "@/lib/api/hooks/app/integrations/useApollo";
import {
    PROVIDER_LABELS,
    PUSHABLE_PROVIDERS,
    type IntegrationConnection,
} from "@/lib/api/models/app/integrations/Integration";
import toast from "react-hot-toast/headless";
import type { AppError } from "@/lib/api/client/normalizeError";
import buildError from "@/lib/helper/buildError";
import FilterBar from "./filters/FilterBar";
import useContactBrowseState, { contactBrowseName } from "./filters/useContactBrowseState";
import { hasNarrowingFilters, isCompleteCustomFilter, scopeSearch } from "./filters/helpers";
import { normalizeCustomKey } from "./importShared";
import ContactEdit from "./ContactEdit";
import type { ContactSlideTab } from "./contact-edit/tabs";
import type MiniCampaign from "@/lib/api/models/app/campaigns/MiniCampaign";
import { holdSummary } from "@/lib/api/models/app/contacts/Contact";
import type { ContactCampaignProgress, LeadEngagement, LeadStatus } from "@/lib/api/models/app/contacts/Contact";
import type { CampaignLeadCounts } from "@/lib/api/models/app/contacts/SearchContactsResult";
import ContactsEditBulk from "./ContactsEditBulk";
import PauseLeadDialog from "./PauseLeadDialog";
import ExternalReplyButton from "./ExternalReplyButton";
import { useResumeLead } from "@/lib/api/hooks/app/campaigns/useLeadHold";
import { CC_RESUME_CONFIRM } from "@/lib/leadHold";
import { selectionOf } from "@/lib/api/models/app/contacts/ContactSelection";
import type ContactSelection from "@/lib/api/models/app/contacts/ContactSelection";
import * as rowSelection from "./selection";
import type { RowSelection } from "./selection";
import { NewContactDialog } from "./NewContactDialog";
import ExportDialog from "./ExportDialog";
import ImportWizard, { type ImportStep } from "./ImportWizard";
import RunningImportChip from "./import/RunningImportChip";
import AddFromContactsDialog from "./AddFromContactsDialog";
import AddToSegmentMenu from "@/components/app/segments/AddToSegmentMenu";
import SegmentEditor from "@/components/app/segments/SegmentEditor";
import { filtersToSegment } from "@/components/app/segments/filtersToSegment";
import type { SegmentCondition } from "@/lib/api/models/app/segments/Segment";
import CampaignSegmentsDialog from "@/components/app/segments/CampaignSegmentsDialog";
import LinkedSegmentsStrip from "@/components/app/segments/LinkedSegmentsStrip";
import { linksEmptyReason } from "@/components/app/segments/linkedSegments";
import type { CampaignSegmentLink } from "@/lib/api/models/app/segments/Segment";
import { useAddSegmentToCampaign, useCampaignSegments, useSetSegmentMembers } from "@/lib/api/hooks/app/segments";
import type { ExportScopeContext } from "./ExportDialog";
import useUpdateContactsBulk from "@/lib/api/hooks/app/contacts/useUpdateContactsBulk";
import useAiMetered from "@/hooks/useAiMetered";
import { fmtUsdAbout } from "@/lib/money";
import { AI_ESTIMATE_USD } from "@/lib/aiEstimates";
import SyncSourcesPanel from "./SyncSourcesPanel";
import { columnClass, emptyColumnIds, sortOptions, type ContactColumn, type ContactRow } from "./columns";
import { ColumnChooser, SortMenu, type ViewSortState } from "./ViewControls";
import { useContactView } from "./useContactView";
import { readCachedView } from "@/lib/api/hooks/app/views/useViewPreferences";
import type { SearchContactsSortBy } from "@/lib/api/models/app/contacts/search-contacts.types";
import type { ColumnViewName } from "@/lib/api/models/app/views/ViewPreferences";

import {
    EmptyBlock,
    Page,
    PageBody,
    PageTopbar,
    SectionBar,
    Stat,
    StatStrip,
    TopbarAction,
} from "@/components/layout/Page";
import { SearchInput } from "@/components/ui/field";
import {
    PopoverMenu,
    PopoverMenuContent,
    PopoverMenuItem,
    PopoverMenuLabel,
    PopoverMenuTrigger,
    SelectButton,
} from "@/components/ui/popover-menu";
import { Checkbox } from "@/components/ui/checkbox";
import useCrmProvider from "@/hooks/useCrmProvider";
import { CrmMark } from "@/components/app/crm/crmProviders";
import CrmImportDialog from "./import/CrmImportDialog";

type SubFilter = "all" | "subscribed" | "unsubscribed";

// Mirrors maxIntegrationPushSize on the backend: one synchronous push is a
// live call per contact against the CRM's API.
const MAX_CRM_PUSH = 500;
// The most contacts one Apollo enrichment run takes; the server refuses more.
const MAX_APOLLO_ENRICH = 5000;
// Mirrors research.MaxBatch: every contact is a metered AI run.
const MAX_RESEARCH_BATCH = 500;

export default function ContactsTable({
    current_campaign,
    segment,
}: {
    current_campaign?: MiniCampaign;
    // Scope the list to one segment's members (the segment detail page).
    segment?: { id: string; name: string; color?: string };
}) {
    const confirm = useConfirm();
    const segmentMembers = useSetSegmentMembers();
    // Enrolling a segment writes campaign leads, so it takes the campaign permission.
    const campaignWrite = useWriteGuard("MANAGE_CAMPAIGNS");
    // Ticked rows, or "everything the search matches" minus what was unticked
    // after; see ./selection for the two shapes and what each one means.
    const [rowSel, setRowSel] = React.useState<RowSelection>(rowSelection.emptySelection);
    const [del, setDelete] = React.useState<boolean>(false);
    const [edit, setEdit] = React.useState<string>("");
    // Which tab the drawer opens on. Row click → default (overview); the
    // right-side 3-dots → "details", mirroring the mailbox 3-dots → settings.
    const [editTab, setEditTab] = React.useState<ContactSlideTab | undefined>(undefined);
    const openContact = React.useCallback((id: string, tab?: ContactSlideTab) => {
        setEditTab(tab);
        setEdit(id);
    }, []);
    const [bulkEdit, setBulkEdit] = React.useState<boolean>(false);
    const [newOpen, setNewOpen] = React.useState<boolean>(false);
    const [exportOpen, setExportOpen] = React.useState<boolean>(false);
    const [syncOpen, setSyncOpen] = React.useState<boolean>(false);
    const [fromContactsOpen, setFromContactsOpen] = React.useState<boolean>(false);
    const [fromSegmentOpen, setFromSegmentOpen] = React.useState<boolean>(false);
    // A filter saved as a segment: the panel's draft becomes the editor's preset.
    const [segmentPreset, setSegmentPreset] = React.useState<{ conditions: SegmentCondition[] } | null>(null);
    const navigate = useNavigate();
    // ?category=<id> pre-filters the list (the Categories tab links here).
    const [params, setParams] = useSearchParams();

    // An open import lives in the URL (?import=<id>&importStep=<step>), so a
    // reload reopens it where it was. "new" is the upload step before a draft exists.
    const [importOpen, setImportOpen] = React.useState<boolean>(() => params.has("import"));
    const [importId, setImportId] = React.useState<string | null>(() => {
        const id = params.get("import");
        return id && id !== "new" ? id : null;
    });
    const [importStep, setImportStep] = React.useState<ImportStep | undefined>(
        () => (params.get("importStep") as ImportStep) ?? undefined,
    );
    // Provider mode adds a list import; its draft continues in the same wizard.
    const { isExternal, crm } = useCrmProvider();
    const [crmImportOpen, setCrmImportOpen] = React.useState(false);
    const continueImport = React.useCallback((id: string, step: ImportStep) => {
        setCrmImportOpen(false);
        setImportId(id);
        setImportStep(step);
        setImportOpen(true);
    }, []);
    const routeImport = React.useCallback(
        (id: string | null, step: ImportStep) => {
            setParams(
                (prev) => {
                    const next = new URLSearchParams(prev);
                    next.set("import", id ?? "new");
                    next.set("importStep", step);
                    return next;
                },
                { replace: true },
            );
        },
        [setParams],
    );
    const closeImport = React.useCallback(() => {
        setImportOpen(false);
        setImportId(null);
        setImportStep(undefined);
        setParams(
            (prev) => {
                const next = new URLSearchParams(prev);
                next.delete("import");
                next.delete("importStep");
                return next;
            },
            { replace: true },
        );
    }, [setParams]);

    // ?contact=<id> opens that contact's drawer (the CRM's "Open in Warmbly" links here).
    const deepContact = params.get("contact");
    React.useEffect(() => {
        if (deepContact) openContact(deepContact);
    }, [deepContact, openContact]);
    // Closing the drawer drops the param, so a reload does not reopen it.
    const prevEdit = React.useRef(edit);
    React.useEffect(() => {
        const was = prevEdit.current;
        prevEdit.current = edit;
        if (!was || edit) return;
        setParams(
            (prev) => {
                if (!prev.has("contact")) return prev;
                const next = new URLSearchParams(prev);
                next.delete("contact");
                return next;
            },
            { replace: true },
        );
    }, [edit, setParams]);

    // The member's saved layout for this list: its columns and its sort. The
    // Leads tab and the contacts page are two views with two layouts.
    const viewName: ColumnViewName = current_campaign ? "campaign_leads" : "contacts";
    const view = useContactView(viewName);

    const browseName = contactBrowseName(current_campaign?.id, segment?.id);
    const filterBarKey = `${view.scope.userId}:${view.scope.orgId}:${browseName}`;
    const category = !segment && !current_campaign ? params.get("category") ?? undefined : undefined;
    const [searchProps, setSearchProps] = useContactBrowseState({
        campaignId: current_campaign?.id, segmentId: segment?.id, category,
        initialSort: () => {
            const cached = readCachedView(view.scope, viewName)?.sort;
            return { sort_by: (cached?.by ?? "created_at") as SearchContactsSortBy, reverse: cached?.reverse ?? false };
        },
        clearCategoryIntent: () => setParams((prev) => {
            const next = new URLSearchParams(prev);
            next.delete("category");
            return next;
        }, { replace: true }),
    });

    // The saved sort applies once the server's copy is in hand, and only when
    // it differs from what is already applied, so a change made here (which
    // writes the same sort back) does not re-apply itself.
    const appliedSortRef = React.useRef<string | null>(null);
    React.useEffect(() => {
        if (!view.loaded) return;
        const saved = view.savedSort;
        const sig = `${view.scope.userId}:${view.scope.orgId}:${viewName}:${saved ? `${saved.by}:${saved.reverse}` : "default"}`;
        if (appliedSortRef.current === sig) return;
        appliedSortRef.current = sig;
        setSearchProps((prev) => ({
            ...prev,
            sort_by: (saved?.by ?? "created_at") as SearchContactsSortBy,
            reverse: saved?.reverse ?? false,
        }));
    }, [view.loaded, view.savedSort, view.scope.userId, view.scope.orgId, viewName, setSearchProps]);
    const sortState: ViewSortState = { by: searchProps.sort_by, reverse: searchProps.reverse };
    function changeSort(next: ViewSortState) {
        appliedSortRef.current = `${view.scope.userId}:${view.scope.orgId}:${viewName}:${next.by}:${next.reverse}`;
        setSearchProps((s) => ({ ...s, sort_by: next.by, reverse: next.reverse }));
        view.setSort({ by: next.by, reverse: next.reverse });
    }
    // A header click: the same column flips direction, a new one starts the
    // way its kind reads best (A to Z for text, newest or most first otherwise).
    function sortByColumn(col: ContactColumn) {
        if (!col.sortKey) return;
        if (searchProps.sort_by === col.sortKey) changeSort({ by: col.sortKey, reverse: !searchProps.reverse });
        else changeSort({ by: col.sortKey, reverse: !!col.sortAsc });
    }
    function resetView() {
        view.reset();
        appliedSortRef.current = "default";
        setSearchProps((s) => ({ ...s, sort_by: "created_at", reverse: false }));
    }

    // The table, bulk actions and segment draft all use the same complete rules.
    const searchOptions = React.useMemo(
        () => ({
            ...searchProps,
            custom_field_filters: searchProps.custom_field_filters
                .filter(isCompleteCustomFilter)
                .map((f) => ({ ...f, name: normalizeCustomKey(f.name) })),
        }),
        [searchProps],
    );
    const contactsData = useSearchContacts({ options: searchOptions });
    // A remembered Skipped filter is dropped when the backend is a release that does not know it.
    const statusRefused = searchProps.lead_status === "skipped" && (contactsData.error as AppError | null)?.code === "invalid_lead_status";
    React.useEffect(() => {
        if (statusRefused) setSearchProps((s) => ({ ...s, lead_status: undefined }));
    }, [statusRefused, setSearchProps]);

    function saveAsSegment() {
        const { conditions, dropped } = filtersToSegment(searchOptions, current_campaign?.id);
        if (searchOptions.custom_field_filters.some((f) => f.type === "equal" || f.type === "not_equal")) {
            toast("Segment text filters ignore case. Check the match count before saving.");
        }
        if (dropped.length > 0) toast(`Not carried over: ${dropped.join(", ")}. Add a condition for it in the editor.`);
        setSegmentPreset({ conditions });
    }

    // The stat strip's subscription facet is the same filter the bar exposes,
    // so it goes to the server: the total, the pages and "select all matching"
    // then all agree with what the strip says.
    const subFilter: SubFilter =
        searchProps.subscribed === undefined ? "all" : searchProps.subscribed ? "subscribed" : "unsubscribed";
    const setSubFilter = (v: SubFilter) =>
        setSearchProps((s) => ({ ...s, subscribed: v === "all" ? undefined : v === "subscribed" }));

    const clearSelection = React.useCallback(() => setRowSel(rowSelection.emptySelection), []);
    const isRowSelected = React.useCallback((id: string) => rowSelection.isRowSelected(rowSel, id), [rowSel]);
    // A different result set makes a select-all stale and a tick list
    // meaningless, so the selection resets with the filters. Sort is excluded:
    // it reorders the same rows.
    const selectionScope = React.useMemo(() => {
        const { sort_by: _sortBy, reverse: _reverse, ...rest } = searchOptions;
        return JSON.stringify(rest);
    }, [searchOptions]);
    React.useEffect(() => {
        clearSelection();
    }, [selectionScope, clearSelection]);

    // Inside a segment, "remove" pins the contact out as a manual exclude so
    // it stays out even while the conditions still match it.
    async function excludeFromSegment() {
        if (!segment || selectionCount === 0 || segmentMembers.isPending) return;
        try {
            const removed = await segmentMembers.mutateAsync({ id: segment.id, selection, mode: "exclude" });
            toast.success(`Removed ${removed.toLocaleString()} contact${removed === 1 ? "" : "s"} from ${segment.name}`);
            clearSelection();
        } catch (err) {
            toast.error(buildError(err as AppError));
        }
    }
    const contactsBulkDelete = useDeleteContacts();
    const bulkUpdate = useUpdateContactsBulk();
    // Linked segments (live audience) for the strip and badge on a Leads tab.
    const campaignSegments = useCampaignSegments(current_campaign?.id, !!current_campaign);
    const linkedSegments = React.useMemo(() => campaignSegments.data ?? [], [campaignSegments.data]);
    // Members removed from the campaign by hand are held out of automatic
    // enrolment; the one-shot enrol clears those records and adds them back.
    const reenrol = useAddSegmentToCampaign();
    const reenrolling = reenrol.isPending ? (reenrol.variables?.id ?? null) : null;
    // One link from the strip, or every link with held-out members from the
    // empty state; the one-shot enrol clears the removals segment by segment.
    function reenrolSegments(links: CampaignSegmentLink[]) {
        if (!current_campaign || reenrol.isPending || links.length === 0) return;
        const held = links.reduce((n, l) => n + l.held_out_count, 0);
        const names = links.map((l) => l.name).join(", ");
        confirm?.show(
            `Add the ${held.toLocaleString()} held-out member${held === 1 ? "" : "s"} of ${names} back to this campaign? Every current member of ${links.length === 1 ? "the segment" : "these segments"} becomes a lead again, including the ones removed by hand.`,
            async () => {
                let added = 0;
                try {
                    for (const l of links) {
                        const res = await reenrol.mutateAsync({ id: l.segment_id, campaignId: current_campaign.id });
                        added += res.added;
                    }
                    toast.success(`Added ${added.toLocaleString()} lead${added === 1 ? "" : "s"} back`);
                } catch (err) {
                    toast.error(buildError(err as AppError));
                }
            },
        );
    }
    // A linked-segment chip scopes the list to that segment's leads; clicking
    // the active one shows every lead again.
    const activeSegmentId = searchProps.segment_ids?.length === 1 ? searchProps.segment_ids[0] : undefined;
    const toggleSegmentScope = (id: string) =>
        setSearchProps((s) => ({ ...s, segment_ids: activeSegmentId === id ? undefined : [id] }));
    // The list's own scope with nothing narrowing it: what "clear filters"
    // returns to, and what "everyone" means in the export dialog here.
    const baseFilters = React.useMemo<SearchContacts>(
        () => ({
            ...scopeSearch({ campaignId: current_campaign?.id, segmentId: segment?.id }),
            sort_by: searchProps.sort_by,
            reverse: searchProps.reverse,
        }),
        [current_campaign, segment, searchProps.sort_by, searchProps.reverse],
    );
    const exportScope = React.useMemo<ExportScopeContext | undefined>(() => {
        if (current_campaign) return { kind: "campaign", name: current_campaign.name, baseFilters };
        if (segment) return { kind: "segment", name: segment.name, baseFilters };
        return undefined;
    }, [current_campaign, segment, baseFilters]);
    const [filterResetToken, setFilterResetToken] = React.useState(0);

    // In a campaign, "remove" detaches the leads; the contacts themselves stay.
    async function removeFromCampaign(target: ContactSelection, count: number) {
        if (!current_campaign || count === 0 || bulkUpdate.isPending) return;
        try {
            const updated = await bulkUpdate.mutateAsync({
                ...target,
                add_campaigns: [],
                remove_campaigns: [current_campaign.id],
                fields: [],
            });
            const n = updated.length || count;
            toast.success(`Removed ${n.toLocaleString()} lead${n === 1 ? "" : "s"} from ${current_campaign.name}`);
            clearSelection();
        } catch (err) {
            toast.error(buildError(err as AppError));
        }
    }

    // Connected CRM targets the "Push to CRM" bulk action can reach. Driven by
    // the org's live connections (backend enforces the push permission).
    const connectionsQuery = useIntegrationConnections();
    const pushContacts = usePushContacts();
    const pushTargets = React.useMemo<IntegrationConnection[]>(
        () =>
            (connectionsQuery.data?.connections ?? []).filter(
                (c) =>
                    PUSHABLE_PROVIDERS.includes(c.provider) &&
                    (c.status === "connected" || c.status === "degraded") &&
                    // In provider mode contacts sync to that CRM on their own.
                    !(isExternal && c.provider === crm.id),
            ),
        [connectionsQuery.data, isExternal, crm.id],
    );

    // Connected Apollo accounts the "Enrich" bulk action can use.
    const startEnrich = useStartApolloEnrichment();
    const apolloTargets = React.useMemo<IntegrationConnection[]>(
        () =>
            (connectionsQuery.data?.connections ?? []).filter(
                (c) => c.provider === "apollo" && (c.status === "connected" || c.status === "degraded"),
            ),
        [connectionsQuery.data],
    );

    function enrichWithApollo(connectionId: string, overwrite: boolean) {
        if (selectionCount === 0 || startEnrich.isPending) return;
        if (selectionCount > MAX_APOLLO_ENRICH) {
            toast.error(`Apollo enrichment takes up to ${MAX_APOLLO_ENRICH.toLocaleString()} contacts at a time. Narrow the selection and try again.`);
            return;
        }
        const n = selectionCount.toLocaleString();
        confirm.show(
            `Enrich ${n} contact${selectionCount === 1 ? "" : "s"} with Apollo? Apollo charges one credit for each person it finds. ${
                overwrite ? "Fields that already have a value are replaced." : "Only empty fields are filled in."
            }`,
            async () => {
                try {
                    await startEnrich.mutateAsync({ connectionId, selection, overwrite });
                    toast.success("Enrichment started. Progress is on the Apollo page.");
                    clearSelection();
                } catch (err) {
                    toast.error(buildError(err as AppError));
                    throw err;
                }
            },
        );
    }

    async function pushToCRM(connectionId: string, providerLabel: string) {
        if (selectionCount === 0 || pushContacts.isPending) return;
        // The push is a live call per contact against the CRM, so the server
        // caps it; say so here instead of letting the request fail.
        if (selectionCount > MAX_CRM_PUSH) {
            toast.error(`Push to CRM takes up to ${MAX_CRM_PUSH.toLocaleString()} contacts at a time. Narrow the selection and try again.`);
            return;
        }
        const t = toast.loading(`Pushing ${selectionCount.toLocaleString()} to ${providerLabel}…`);
        try {
            const res = await pushContacts.mutateAsync({ connectionId, ...selection });
            if (res.pushed === 0) {
                toast.error(
                    `Couldn't push to ${providerLabel}${res.failed ? ` (${res.failed} failed)` : ""}`,
                    { id: t },
                );
            } else if (res.failed > 0) {
                toast.success(`Pushed ${res.pushed} to ${providerLabel}, ${res.failed} failed`, { id: t });
            } else {
                toast.success(`Pushed ${res.pushed} to ${providerLabel}`, { id: t });
            }
        } catch (err) {
            toast.error(buildError(err as AppError), { id: t });
        }
    }

    const contacts = contactsData.contacts;
    const matchCount = contactsData.data?.pages[0]?.pagination.total ?? undefined;
    const total = matchCount ?? 0;
    const waiting = contactsData.fetchStatus === "paused";
    const filterResults = { total: matchCount, waiting, loading: contactsData.isFetching, error: contactsData.isError };
    const rows = React.useMemo(() => contacts ?? [], [contacts]);

    // Optional-data columns (phone, company, custom fields) that no contact in
    // this list has a value for step aside instead of showing a column of dashes.
    const emptyColumns = React.useMemo(() => emptyColumnIds(view.columns, rows), [rows, view.columns]);
    const tableColumns = React.useMemo(
        () => view.columns.filter((col) => !emptyColumns.has(col.id)),
        [view.columns, emptyColumns],
    );

    const viewControls = (
        <>
            <SortMenu sort={sortState} options={sortOptions(viewName)} customKeys={view.customKeys} onChange={changeSort} />
            <ColumnChooser
                visible={view.columns}
                empty={emptyColumns}
                available={view.available}
                customized={view.customized}
                onChange={view.setColumns}
                onReset={resetView}
            />
        </>
    );

    // What every bulk action applies to, and how many contacts that is. In
    // select-all mode the server resolves the filter, so the count here is the
    // search total minus whatever was unticked after.
    const loadedIDs = React.useMemo(() => rows.map((c) => c.id), [rows]);
    const selection = React.useMemo<ContactSelection>(
        () => rowSelection.toRequest(rowSel, searchOptions),
        [rowSel, searchOptions],
    );
    const selectionCount = rowSelection.selectionCount(rowSel, total);
    // Ticking every loaded row still leaves the rest of the match set behind;
    // that gap is what the banner offers to close.
    const loadedAllSelected = rowSelection.allLoadedSelected(rowSel, loadedIDs);
    const canSelectAllMatching = rowSelection.canSelectAllMatching(rowSel, loadedIDs, total);

    // Prefer the server's org-wide facet counts (first page's `counts` block) so
    // the stat strip is accurate at scale. Before that lands, fall back to a
    // count over the loaded rows so the strip isn't blank on first paint.
    const serverCounts = contactsData.data?.pages[0]?.counts;
    const counts = React.useMemo(() => {
        if (serverCounts) {
            return {
                total: serverCounts.total,
                subscribed: serverCounts.subscribed,
                unsubscribed: serverCounts.unsubscribed,
                inCampaign: serverCounts.in_campaign,
                exact: true,
            };
        }
        const stats = { total: contacts?.length ?? 0, subscribed: 0, unsubscribed: 0, inCampaign: 0, exact: false };
        for (const c of contacts ?? []) {
            if (c.subscribed) stats.subscribed++;
            else stats.unsubscribed++;
            if (c.campaigns && c.campaigns.length > 0) stats.inCampaign++;
        }
        return stats;
    }, [serverCounts, contacts]);

    const toggleAll = () => setRowSel((s) => rowSelection.toggleLoaded(s, loadedIDs));
    const selectAllMatching = () => setRowSel(rowSelection.selectAllMatching());

    async function bulkDelete(target: ContactSelection, count: number) {
        if (count === 0) return;
        try {
            confirm?.setLoading(true);
            try {
                setDelete(true);
                await toast.promise(contactsBulkDelete.mutateAsync(target), {
                    loading: `Deleting ${count.toLocaleString()} ${count === 1 ? "contact" : "contacts"}…`,
                    success: count === 1 ? "Contact deleted" : "Contacts deleted",
                    error: (err: AppError) => buildError(err),
                });
                clearSelection();
            } finally {
                setDelete(false);
            }
        } finally {
            confirm?.setLoading(false);
            confirm?.setShow(false);
        }
    }

    // Bulk AI research. Confirms the estimated cost before queuing;
    // runs drain in the background and the tab refreshes live via realtime.
    const batchResearch = useBatchResearch();
    const metered = useAiMetered();
    function bulkResearch() {
        if (selectionCount === 0) return;
        if (selectionCount > MAX_RESEARCH_BATCH) {
            toast.error(`Research takes up to ${MAX_RESEARCH_BATCH.toLocaleString()} contacts at a time. Narrow the selection and try again.`);
            return;
        }
        confirm?.show(
            `Research ${selectionCount.toLocaleString()} ${selectionCount === 1 ? "contact" : "contacts"}? ${
                metered
                    ? `This costs ${fmtUsdAbout(selectionCount * AI_ESTIMATE_USD.researchRun)} from the workspace balance and runs`
                    : "This runs"
            } in the background.`,
            async () => {
                const res = await batchResearch.mutateAsync({ selection, objective: "" });
                toast.success(`Queued research for ${res.queued.toLocaleString()} contacts`);
                clearSelection();
            },
        );
    }

    // Bulk verification actions. A re-check is queued and each row's mark
    // updates live as its verdict lands; marking deliverable is immediate.
    const verification = useRequestContactVerification();
    function bulkVerify() {
        if (selectionCount === 0) return;
        confirm?.show(
            `Re-verify ${selectionCount.toLocaleString()} ${selectionCount === 1 ? "address" : "addresses"}? Current verdicts stand until the new ones land in the background${
                selectionCount > 50 ? " over the next few minutes" : ""
            }.`,
            async () => {
                const res = await verification.mutateAsync({ ...selection, action: "verify" });
                const notice = reverifyNotice(res, "address", "addresses");
                if (notice.warn) toast(notice.text, { icon: "⚠️" });
                else toast.success(notice.text);
                clearSelection();
            },
        );
    }
    function bulkMarkDeliverable() {
        if (selectionCount === 0) return;
        confirm?.show(
            `Mark ${selectionCount.toLocaleString()} ${selectionCount === 1 ? "address" : "addresses"} deliverable? Campaigns will send to them even if verification refused them. Use this for a list you verified elsewhere.`,
            async () => {
                const res = await verification.mutateAsync({ ...selection, action: "mark_deliverable" });
                toast.success(`${res.affected.toLocaleString()} marked deliverable`);
                clearSelection();
            },
        );
    }

    const embedded = !!current_campaign;

    // Per-lead hold. Pausing opens a dialog (a date, or no end at all);
    // resuming is one call, so the row acts straight away.
    const [pauseTarget, setPauseTarget] = React.useState<{ id: string; name: string } | null>(null);
    const resumeLead = useResumeLead();
    const canSend = usePermission("SEND_CAMPAIGNS");
    // An approval needs the send permission; lifting any other hold needs campaign write access.
    const canLiftHold = React.useCallback((source?: string) => (source !== "sender_verification" && (source === "review" ? canSend : campaignWrite.allowed)), [canSend, campaignWrite.allowed]);
    const queryClient = useQueryClient();
    const resumeOne = React.useCallback(
        (contactId: string, source?: string) => {
            if (!current_campaign) return;
            // A lead waiting for review is released by an approval, which needs the send permission.
            if (source === "review" && !canSend) {
                toast.error("Approving a lead needs the Send campaigns permission.");
                return;
            }
            const run = async () => {
                try {
                    await toast.promise(
                        (async () => {
                            if (source === "review") {
                                const res = await approveCampaignLeads(current_campaign.id, { contact_ids: [contactId] });
                                refreshReview(queryClient, current_campaign.id);
                                return res.released;
                            }
                            await resumeLead.mutateAsync({ campaignId: current_campaign.id, contactId });
                            return 1;
                        })(),
                        {
                            loading: source === "review" ? "Approving lead…" : "Resuming lead…",
                            success: (released) =>
                                source !== "review" ? "Lead resumed" : released > 0 ? "Approved" : "This lead was no longer waiting for approval.",
                            error: (err: AppError) => buildError(err),
                        },
                    );
                } catch {
                    /* toast.promise already surfaced it */
                }
            };
            if (source === "cc") confirm.show(CC_RESUME_CONFIRM, run);
            else void run();
        },
        [current_campaign, resumeLead, confirm, canSend, queryClient],
    );

    // Leads-view scope chips write straight into the search request, so the
    // rows, the total and pagination all come from the server for that scope.
    // Anything that narrows the list beyond its scope (the campaign or the
    // segment): an empty result then means "nothing matches", not "no leads".
    const narrowed = hasNarrowingFilters(searchProps, baseFilters);
    const setLeadStatus = (v: LeadStatus | undefined) =>
        setSearchProps((s) => ({ ...s, lead_status: s.lead_status === v ? undefined : v }));
    const setEngagement = (v: LeadEngagement | undefined) =>
        setSearchProps((s) => ({ ...s, engagement: s.engagement === v ? undefined : v }));
    const clearLeadFilters = () => {
        setSearchProps(baseFilters);
        setFilterResetToken((n) => n + 1);
    };
    // Why a campaign with linked segments still has no leads, in one line;
    // unknown while the links are still loading or failed to load.
    const linkedEmptyReason =
        current_campaign && campaignSegments.isSuccess && linkedSegments.length > 0
            ? linksEmptyReason(linkedSegments)
            : null;
    const linksPending = !!current_campaign && campaignSegments.isPending;
    const heldOutLinks = linkedSegments.filter((l) => l.held_out_count > 0);
    const heldOut = heldOutLinks.reduce((n, l) => n + l.held_out_count, 0);
    const canReenrol = heldOut > 0 && campaignWrite.allowed;
    const tableNode = (
        <ContactsTableBody
            campaign={current_campaign}
            embedded={embedded}
            isLoading={contactsData.isPending}
            isError={contactsData.isError}
            errorMessage={(contactsData.error as Error | undefined)?.message ?? "Request failed."}
            onRetry={() => contactsData.refetch()}
            isRefetching={contactsData.isFetching && !contactsData.isPending}
            contacts={rows}
            columns={tableColumns}
            sort={sortState}
            onSort={sortByColumn}
            isRowSelected={isRowSelected}
            onToggle={(id, on) => setRowSel((s) => rowSelection.toggleRow(s, id, on))}
            isSelectedAll={loadedAllSelected}
            onToggleAll={toggleAll}
            banner={
                <SelectAllBanner
                    noun={current_campaign ? "lead" : segment ? "member" : "contact"}
                    selectAll={rowSel.all}
                    count={selectionCount}
                    loadedCount={rows.length}
                    total={total}
                    canSelectAllMatching={canSelectAllMatching}
                    onSelectAllMatching={selectAllMatching}
                    onClear={clearSelection}
                />
            }
            onRowClick={openContact}
            onDelete={(id) =>
                confirm?.show(`Delete this contact?`, async () => {
                    await bulkDelete(selectionOf(id), 1);
                })
            }
            onRemoveFromCampaign={
                embedded
                    ? (id) =>
                          confirm?.show(
                              "Remove this lead from the campaign? The contact stays in your workspace.",
                              async () => removeFromCampaign(selectionOf(id), 1),
                          )
                    : undefined
            }
            onPauseLead={embedded && campaignWrite.allowed ? (id, name) => setPauseTarget({ id, name }) : undefined}
            onResumeLead={embedded && (campaignWrite.allowed || canSend) ? resumeOne : undefined}
            canLiftHold={canLiftHold}
            emptyTitle={
                subFilter !== "all"
                    ? `No ${subFilter} contacts`
                    : narrowed
                        ? current_campaign
                            ? "No leads match"
                            : "No contacts match"
                        : linkedEmptyReason
                            ? "No leads from your linked segments yet"
                            : linksPending
                                ? "No leads loaded yet"
                                : current_campaign
                                    ? "No contacts in this campaign"
                                : segment
                                    ? "No contacts in this segment"
                                    : "No contacts yet"
            }
            emptyBody={
                subFilter !== "all"
                    ? "Switch to All to see the full list."
                    : narrowed
                        ? `Clear the filters to see every ${current_campaign ? "lead" : "contact"}.`
                        : linkedEmptyReason
                            ? linkedEmptyReason
                            : linksPending
                                ? "Checking the campaign's linked segments…"
                                : current_campaign
                                    ? campaignSegments.isError
                                        ? "Pick people from your contacts, import a file, or add one by hand. The linked segments could not be loaded."
                                        : "Pick people from your contacts, link a segment, import a file, or add one by hand."
                                : segment
                                    ? "Nothing matches it yet. Pin people in from your contacts, import a file, or add one by hand."
                                    : "Add or upload contacts to get started."
            }
            emptyCta={
                subFilter !== "all" ? (
                    <TopbarAction variant="ghost" onClick={() => setSubFilter("all")}>
                        Show all
                    </TopbarAction>
                ) : narrowed ? (
                    <TopbarAction variant="ghost" onClick={clearLeadFilters}>
                        {current_campaign ? "Show all leads" : "Clear filters"}
                    </TopbarAction>
                ) : linksPending ? null : current_campaign ? (
                    <div className="flex flex-wrap items-center justify-center gap-1.5">
                        {canReenrol && (
                            <TopbarAction
                                icon={<UserPlusIcon className="w-3 h-3" />}
                                onClick={() => reenrolSegments(heldOutLinks)}
                                disabled={reenrol.isPending}
                            >
                                Add {heldOut.toLocaleString()} back
                            </TopbarAction>
                        )}
                        <TopbarAction
                            writes
                            variant={canReenrol ? "ghost" : "primary"}
                            icon={<UsersIcon className="w-3 h-3" />}
                            onClick={() => setFromContactsOpen(true)}
                        >
                            From contacts
                        </TopbarAction>
                        <TopbarAction
                            variant="ghost"
                            icon={<LayersIcon className="w-3 h-3" />}
                            onClick={() => campaignWrite.guard(() => setFromSegmentOpen(true))({})}
                        >
                            {linkedSegments.length > 0 || campaignSegments.isError ? "Manage segments" : "Link a segment"}
                        </TopbarAction>
                        <TopbarAction
                            writes
                            variant="ghost"
                            icon={<UploadIcon className="w-3 h-3" />}
                            onClick={() => setImportOpen(true)}
                        >
                            Import file
                        </TopbarAction>
                    </div>
                ) : segment ? (
                    <div className="flex flex-wrap items-center justify-center gap-1.5">
                        <TopbarAction
                            writes
                            icon={<UsersIcon className="w-3 h-3" />}
                            onClick={() => setFromContactsOpen(true)}
                        >
                            Add contacts
                        </TopbarAction>
                        <TopbarAction
                            writes
                            variant="ghost"
                            icon={<UploadIcon className="w-3 h-3" />}
                            onClick={() => setImportOpen(true)}
                        >
                            Import file
                        </TopbarAction>
                        <TopbarAction
                            writes
                            variant="ghost"
                            icon={<UserPlusIcon className="w-3 h-3" />}
                            onClick={() => setNewOpen(true)}
                        >
                            New contact
                        </TopbarAction>
                    </div>
                ) : (
                    <TopbarAction
                        writes
                        icon={<UserPlusIcon className="w-3 h-3" />}
                        onClick={() => setNewOpen(true)}
                    >
                        New contact
                    </TopbarAction>
                )
            }
            hasNextPage={!!contactsData.hasNextPage}
            isFetchingNextPage={contactsData.isFetchingNextPage}
            onLoadMore={() => contactsData.fetchNextPage()}
            nextPageFailed={contactsData.isFetchNextPageError}
            loadedCount={contacts?.length ?? 0}
            totalCount={total}
        />
    );

    if (embedded) {
        return (
            <>
                <SectionBar label="Leads" count={matchCount}>
                    <SearchInput
                        value={searchProps.query}
                        onChange={(v) => setSearchProps((s) => ({ ...s, query: v }))}
                        placeholder="Search leads…"
                        className="w-full sm:w-56"
                    />
                    {viewControls}
                    <TopbarAction
                        variant="ghost"
                        icon={<LayersIcon className="w-3 h-3" />}
                        onClick={() => campaignWrite.guard(() => setFromSegmentOpen(true))({})}
                    >
                        Segments
                        {(campaignSegments.data?.length ?? 0) > 0 ? ` (${campaignSegments.data?.length})` : ""}
                    </TopbarAction>
                    <TopbarAction
                        writes
                        variant="ghost"
                        icon={<UsersIcon className="w-3 h-3" />}
                        onClick={() => setFromContactsOpen(true)}
                    >
                        From contacts
                    </TopbarAction>
                    <TopbarAction
                        writes
                        variant="ghost"
                        icon={<UploadIcon className="w-3 h-3" />}
                        onClick={() => setImportOpen(true)}
                    >
                        Import
                    </TopbarAction>
                    {isExternal && (
                        <TopbarAction
                            variant="ghost"
                            icon={<CrmMark provider={crm.id} className="w-3 h-3" />}
                            onClick={() => setCrmImportOpen(true)}
                        >
                            From {crm.name}
                        </TopbarAction>
                    )}
                    <TopbarAction
                        variant="ghost"
                        icon={<SheetIcon className="w-3 h-3" />}
                        onClick={() => setSyncOpen(true)}
                    >
                        Sheet sync
                    </TopbarAction>
                    <TopbarAction
                        variant="ghost"
                        icon={<DownloadIcon className="w-3 h-3" />}
                        onClick={() => setExportOpen(true)}
                    >
                        Export
                    </TopbarAction>
                    <TopbarAction
                        writes
                        icon={<UserPlusIcon className="w-3 h-3" />}
                        onClick={() => setNewOpen(true)}
                    >
                        Add lead
                    </TopbarAction>
                </SectionBar>
                <LinkedSegmentsStrip
                    links={linkedSegments}
                    activeSegmentId={activeSegmentId}
                    onToggle={toggleSegmentScope}
                    onManage={() => campaignWrite.guard(() => setFromSegmentOpen(true))({})}
                    onReenrol={campaignWrite.allowed ? (l) => reenrolSegments([l]) : undefined}
                    reenrolling={reenrolling}
                />
                <FilterBar
                    key={filterBarKey}
                    browseName={browseName}
                    filters={searchProps}
                    setFilters={setSearchProps}
                    activeCampaign={current_campaign}
                    resetToken={filterResetToken}
                    {...filterResults}
                    skippedStatus={contactsData.data?.pages[0]?.lead_counts?.skipped !== undefined}
                    onSaveAsSegment={saveAsSegment}
                />
                <LeadProgressStrip
                    contacts={contacts}
                    total={matchCount}
                    hasMore={!!contactsData.hasNextPage}
                    serverCounts={contactsData.data?.pages[0]?.lead_counts}
                    leadStatus={searchProps.lead_status}
                    engagement={searchProps.engagement}
                    onLeadStatus={setLeadStatus}
                    onEngagement={setEngagement}
                />
                {tableNode}
                <SelectionBar
                    count={selectionCount}
                    deleting={del}
                    pushTargets={pushTargets}
                    pushing={pushContacts.isPending}
                    onPush={pushToCRM}
                    apolloTargets={apolloTargets}
                    enriching={startEnrich.isPending}
                    onEnrich={enrichWithApollo}
                    onBulkEdit={() => setBulkEdit(true)}
                    onResearch={bulkResearch}
                    researching={batchResearch.isPending}
                    onVerify={bulkVerify}
                    onMarkDeliverable={bulkMarkDeliverable}
                    verifying={verification.isPending}
                    onDelete={() =>
                        confirm?.show(
                            deletePrompt(selectionCount),
                            () => bulkDelete(selection, selectionCount),
                        )
                    }
                    onClear={clearSelection}
                    selection={selection}
                    segment={segment}
                    onExclude={excludeFromSegment}
                    excluding={segmentMembers.isPending}
                    campaign={current_campaign}
                    canMarkReply={campaignWrite.allowed}
                    onRemoveFromCampaign={() =>
                        confirm?.show(
                            `Remove ${selectionCount.toLocaleString()} lead${selectionCount === 1 ? "" : "s"} from this campaign? The contacts stay in your workspace.`,
                            async () => removeFromCampaign(selection, selectionCount),
                        )
                    }
                    removing={bulkUpdate.isPending}
                />
                <ContactEdit
                    contacts={contacts ?? []}
                    active={edit}
                    setActive={setEdit}
                />
                <ContactsEditBulk
                    active={bulkEdit}
                    setActive={setBulkEdit}
                    selection={selection}
                    count={selectionCount}
                    onDone={clearSelection}
                    scope={current_campaign ? { kind: "campaign", name: current_campaign.name } : undefined}
                />
                {current_campaign && (
                    <PauseLeadDialog
                        open={!!pauseTarget}
                        onClose={() => setPauseTarget(null)}
                        campaign={current_campaign}
                        lead={pauseTarget}
                    />
                )}
                <NewContactDialog open={newOpen} onClose={() => setNewOpen(false)} campaign={current_campaign} />
                <SyncSourcesPanel
                    open={syncOpen}
                    onClose={() => setSyncOpen(false)}
                    campaign={current_campaign}
                />
                <ImportWizard
                    open={importOpen}
                    onClose={closeImport}
                    lockedCampaign={current_campaign}
                    initialImportId={importId}
                    initialStep={importStep}
                    onRoute={routeImport}
                />
                {isExternal && (
                    <CrmImportDialog
                        open={crmImportOpen}
                        onClose={() => setCrmImportOpen(false)}
                        onContinue={continueImport}
                        target={current_campaign ? `Adding to ${current_campaign.name}` : undefined}
                    />
                )}
                <AddFromContactsDialog
                    open={fromContactsOpen}
                    onClose={() => setFromContactsOpen(false)}
                    campaign={current_campaign}
                />
                <CampaignSegmentsDialog
                    open={fromSegmentOpen}
                    onClose={() => setFromSegmentOpen(false)}
                    campaign={current_campaign}
                />
                <ExportDialog
                    open={exportOpen}
                    onClose={() => setExportOpen(false)}
                    filters={searchOptions}
                    selectedIds={rowSel.all ? [] : rowSel.ids}
                    totalKnown={total}
                    scopeContext={exportScope}
                />
            </>
        );
    }

    return (
        <Page>
            <PageTopbar
                eyebrow={segment ? "Members" : "Contacts"}
                subtitle={
                    contactsData.isPending
                        ? waiting ? "Offline" : "Loading…"
                        : contactsData.isError
                            ? "Failed to load"
                            : segment
                              ? `${total.toLocaleString()} in ${segment.name}`
                              : `${total.toLocaleString()} total`
                }
            >
                {segment && (
                    <TopbarAction
                        writes
                        variant="ghost"
                        icon={<UsersIcon className="w-3 h-3" />}
                        onClick={() => setFromContactsOpen(true)}
                    >
                        Add contacts
                    </TopbarAction>
                )}
                <RunningImportChip
                    onOpen={(id) => {
                        setImportId(id);
                        setImportOpen(true);
                    }}
                />
                <div className="hidden md:contents">
                    <TopbarAction
                        writes
                        variant="ghost"
                        icon={<UploadIcon className="w-3 h-3" />}
                        onClick={() => setImportOpen(true)}
                    >
                        Import
                    </TopbarAction>
                    {isExternal && (
                        <TopbarAction
                            variant="ghost"
                            icon={<CrmMark provider={crm.id} className="w-3 h-3" />}
                            onClick={() => setCrmImportOpen(true)}
                        >
                            Import from {crm.name}
                        </TopbarAction>
                    )}
                    <TopbarAction
                        variant="ghost"
                        icon={<SheetIcon className="w-3 h-3" />}
                        onClick={() => setSyncOpen(true)}
                    >
                        Sheet sync
                    </TopbarAction>
                    <TopbarAction
                        variant="ghost"
                        icon={<DownloadIcon className="w-3 h-3" />}
                        onClick={() => setExportOpen(true)}
                    >
                        Export
                    </TopbarAction>
                </div>
                <div className="md:hidden">
                    <PopoverMenu align="end">
                        <PopoverMenuTrigger asChild>
                            <SelectButton
                                icon={<MoreHorizontalIcon className="w-3.5 h-3.5" />}
                                aria-label="More actions"
                            />
                        </PopoverMenuTrigger>
                        <PopoverMenuContent>
                            <PopoverMenuItem onSelect={() => setImportOpen(true)}>
                                Import
                            </PopoverMenuItem>
                            {isExternal && (
                                <PopoverMenuItem
                                    icon={<CrmMark provider={crm.id} className="w-3.5 h-3.5" />}
                                    onSelect={() => setCrmImportOpen(true)}
                                >
                                    Import from {crm.name}
                                </PopoverMenuItem>
                            )}
                            <PopoverMenuItem onSelect={() => setSyncOpen(true)}>
                                Sheet sync
                            </PopoverMenuItem>
                            <PopoverMenuItem onSelect={() => setExportOpen(true)}>
                                Export
                            </PopoverMenuItem>
                        </PopoverMenuContent>
                    </PopoverMenu>
                </div>
                <TopbarAction
                    writes
                    icon={<UserPlusIcon className="w-3 h-3" />}
                    onClick={() => setNewOpen(true)}
                >
                    New contact
                </TopbarAction>
            </PageTopbar>

            {!segment && <StatStrip cols={4}>
                <Stat
                    label="All"
                    value={contacts ? counts.total : "…"}
                    sub={counts.exact ? "total contacts" : "on this page"}
                    onClick={() => setSubFilter("all")}
                />
                <Stat
                    label="Subscribed"
                    value={contacts ? counts.subscribed : "…"}
                    sub="receiving mail"
                    accent={counts.subscribed > 0}
                    onClick={() => setSubFilter("subscribed")}
                />
                <Stat
                    label="Unsubscribed"
                    value={contacts ? counts.unsubscribed : "…"}
                    sub="suppressed"
                    onClick={() => setSubFilter("unsubscribed")}
                />
                <Stat
                    label="In campaigns"
                    value={contacts ? counts.inCampaign : "…"}
                    sub="active touchpoints"
                    last
                />
            </StatStrip>}

            <SectionBar
                label={segment ? "Segment members" : subFilter === "all" ? "All contacts" : `${subFilter[0].toUpperCase()}${subFilter.slice(1)}`}
                count={matchCount}
            >
                <SearchInput
                    value={searchProps.query}
                    onChange={(v) => setSearchProps((s) => ({ ...s, query: v }))}
                    placeholder="Search by name, email, company…"
                    className="w-full sm:w-72"
                />
                {viewControls}
            </SectionBar>

            <FilterBar
                key={filterBarKey}
                browseName={browseName}
                filters={searchProps}
                setFilters={setSearchProps}
                hideSegments={!!segment}
                resetToken={filterResetToken}
                {...filterResults}
                onSaveAsSegment={saveAsSegment}
            />

            <PageBody>
                {tableNode}
            </PageBody>

            <SelectionBar
                count={selectionCount}
                deleting={del}
                pushTargets={pushTargets}
                pushing={pushContacts.isPending}
                onPush={pushToCRM}
                apolloTargets={apolloTargets}
                enriching={startEnrich.isPending}
                onEnrich={enrichWithApollo}
                onBulkEdit={() => setBulkEdit(true)}
                onResearch={bulkResearch}
                researching={batchResearch.isPending}
                onVerify={bulkVerify}
                onMarkDeliverable={bulkMarkDeliverable}
                verifying={verification.isPending}
                onDelete={() =>
                    confirm?.show(
                        deletePrompt(selectionCount),
                        () => bulkDelete(selection, selectionCount),
                    )
                }
                onClear={clearSelection}
                selection={selection}
                segment={segment}
                onExclude={excludeFromSegment}
                excluding={segmentMembers.isPending}
            />

            <SegmentEditor
                open={segmentPreset !== null}
                onClose={() => setSegmentPreset(null)}
                preset={segmentPreset}
                onSaved={(saved) => navigate({ to: "/app/contacts/segments/$id", params: { id: saved.id } })}
            />
            <ContactEdit contacts={contacts ?? []} active={edit} setActive={setEdit} initialTab={editTab} />
            <ContactsEditBulk
                active={bulkEdit}
                setActive={setBulkEdit}
                selection={selection}
                count={selectionCount}
                onDone={clearSelection}
                scope={segment ? { kind: "segment", name: segment.name } : undefined}
            />
            <NewContactDialog open={newOpen} onClose={() => setNewOpen(false)} segment={segment} />
            {segment && (
                <AddFromContactsDialog
                    open={fromContactsOpen}
                    onClose={() => setFromContactsOpen(false)}
                    target={{ kind: "segment", segment }}
                />
            )}
            <ExportDialog
                open={exportOpen}
                onClose={() => setExportOpen(false)}
                filters={searchOptions}
                selectedIds={rowSel.all ? [] : rowSel.ids}
                totalKnown={total}
                scopeContext={exportScope}
            />
            <ImportWizard
                open={importOpen}
                onClose={closeImport}
                lockedSegment={segment}
                initialImportId={importId}
                initialStep={importStep}
                onRoute={routeImport}
            />
            {isExternal && (
                <CrmImportDialog
                    open={crmImportOpen}
                    onClose={() => setCrmImportOpen(false)}
                    onContinue={continueImport}
                    target={segment ? `Adding to ${segment.name}` : undefined}
                />
            )}
            <SyncSourcesPanel open={syncOpen} onClose={() => setSyncOpen(false)} segment={segment} />
        </Page>
    );
}

function ContactsTableBody({
    campaign,
    embedded,
    isLoading,
    isError,
    errorMessage,
    onRetry,
    isRefetching,
    contacts,
    columns,
    sort,
    onSort,
    isRowSelected,
    onToggle,
    isSelectedAll,
    onToggleAll,
    banner,
    onRowClick,
    onDelete,
    onRemoveFromCampaign,
    onPauseLead,
    onResumeLead,
    canLiftHold,
    emptyTitle,
    emptyBody,
    emptyCta,
    hasNextPage,
    isFetchingNextPage,
    onLoadMore,
    nextPageFailed,
    loadedCount,
    totalCount,
}: {
    campaign?: MiniCampaign;
    embedded?: boolean;
    isLoading: boolean;
    isError: boolean;
    errorMessage: string;
    onRetry: () => void;
    isRefetching: boolean;
    contacts: ContactRow[];
    // The saved view: the columns in order (Name first) and the current sort.
    columns: ContactColumn[];
    sort: ViewSortState;
    onSort: (col: ContactColumn) => void;
    isRowSelected: (id: string) => boolean;
    onToggle: (id: string, on: boolean) => void;
    isSelectedAll: boolean;
    onToggleAll: () => void;
    // Sits between the header and the rows: "select all N matching".
    banner: React.ReactNode;
    onRowClick: (id: string, tab?: ContactSlideTab) => void;
    onDelete: (id: string) => void;
    // In a campaign, the row's destructive action detaches the lead instead
    // of deleting the contact from the whole workspace.
    onRemoveFromCampaign?: (id: string) => void;
    // The per-lead hold, in the campaign Leads view only. Undefined for a
    // member without campaign write access, which takes the control off the
    // row rather than offering one that fails.
    onPauseLead?: (id: string, name: string) => void;
    onResumeLead?: (id: string, source?: string) => void;
    canLiftHold: (source?: string) => boolean;
    emptyTitle: string;
    emptyBody: string;
    emptyCta: React.ReactNode;
    hasNextPage: boolean;
    isFetchingNextPage: boolean;
    onLoadMore: () => void;
    // Whether the failure was the next page rather than a refetch of the whole
    // list, which decides what "Try again" runs.
    nextPageFailed: boolean;
    // How far through the list we are, so "Load more" says how much is left.
    loadedCount: number;
    totalCount: number;
}) {

    if (isLoading) {
        return (
            <div className="divide-y divide-slate-200/60">
                {Array.from({ length: 10 }).map((_, i) => (
                    <div key={i} className="h-11 px-5 flex items-center gap-3">
                        <div className="w-3.5 h-3.5 bg-slate-100 rounded" />
                        <div className="w-6 h-6 rounded-full bg-slate-100 shrink-0" />
                        <div className="h-3 w-40 bg-slate-100 rounded animate-pulse" />
                        <div className="h-3 w-32 bg-slate-100 rounded animate-pulse ml-6" />
                        <div className="ml-auto h-3 w-16 bg-slate-100 rounded animate-pulse" />
                    </div>
                ))}
            </div>
        );
    }
    // A page that fails once rows are loaded is reported in the footer instead;
    // throwing away 500 loaded leads because page 13 failed is worse than the
    // failure. The count is of rows LOADED, not of rows left after the
    // client-side subscription filter, which can hide all of them.
    if (isError && loadedCount === 0) {
        return (
            <div className="px-5 py-12 text-center">
                <div className="mx-auto mb-3 size-8 rounded-md bg-red-50 text-red-600 flex items-center justify-center">
                    <AlertTriangleIcon className="w-4 h-4" />
                </div>
                <p className="text-[12.5px] text-slate-900 font-medium">Couldn't load contacts</p>
                <p className="text-[11.5px] text-slate-500 mt-1 max-w-[44ch] mx-auto leading-relaxed">
                    {errorMessage}
                </p>
                <div className="mt-4 flex items-center justify-center gap-1.5">
                    <button
                        type="button"
                        onClick={onRetry}
                        disabled={isRefetching}
                        className="h-7 px-2.5 rounded-md bg-slate-900 hover:bg-slate-800 text-white text-[12px] font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
                    >
                        {isRefetching ? (
                            <Loader2Icon className="w-3 h-3 animate-spin" />
                        ) : (
                            <RefreshCcwIcon className="w-3 h-3" />
                        )}
                        Try again
                    </button>
                    <button
                        type="button"
                        onClick={() => window.location.reload()}
                        className="h-7 px-2.5 rounded-md border border-slate-200 hover:border-slate-300 text-slate-700 hover:text-slate-900 text-[12px] font-medium transition-colors"
                    >
                        Reload page
                    </button>
                </div>
            </div>
        );
    }
    // "Try again" runs the request that actually failed: the page that did not
    // arrive, or a refetch of the whole list when it was the refetch that broke.
    const retry = nextPageFailed ? onLoadMore : onRetry;
    const retrying = nextPageFailed ? isFetchingNextPage : isRefetching;
    const footer = isError ? (
        <div className="px-5 py-3 flex flex-col items-center gap-2 border-t border-slate-200/60">
            <p className="text-[11.5px] text-slate-500 text-center max-w-[52ch] leading-relaxed">
                <AlertTriangleIcon className="w-3 h-3 inline-block mr-1 -mt-px text-red-500" />
                {errorMessage}
            </p>
            <button
                type="button"
                onClick={retry}
                disabled={retrying}
                className="h-7 px-3 rounded-md border border-slate-200 hover:border-slate-300 text-[12px] text-slate-700 hover:text-slate-900 inline-flex items-center gap-1.5 transition-colors disabled:opacity-50"
            >
                {retrying ? (
                    <Loader2Icon className="w-3 h-3 animate-spin" />
                ) : (
                    <RefreshCcwIcon className="w-3 h-3" />
                )}
                Try again
            </button>
        </div>
    ) : hasNextPage ? (
        <div className="px-5 py-3 flex justify-center border-t border-slate-200/60">
            <button
                onClick={onLoadMore}
                disabled={isFetchingNextPage}
                className="h-7 px-3 rounded-md border border-slate-200 hover:border-slate-300 text-[12px] text-slate-700 hover:text-slate-900 inline-flex items-center gap-1.5 transition-colors disabled:opacity-50"
            >
                {isFetchingNextPage ? (
                    <>
                        <Loader2Icon className="w-3 h-3 animate-spin" />
                        Loading…
                    </>
                ) : (
                    <>
                        <PlusIcon className="w-3 h-3" />
                        Load more
                        {totalCount > loadedCount && (
                            <span className="text-slate-400">
                                · {loadedCount.toLocaleString()} of {totalCount.toLocaleString()}
                            </span>
                        )}
                    </>
                )}
            </button>
        </div>
    ) : null;

    // Rows are loaded but the sub-filter hides all of them: still say so, and
    // still surface a failed page rather than swallowing it.
    if (contacts.length === 0) {
        return (
            <>
                <EmptyBlock title={emptyTitle} body={emptyBody} cta={emptyCta} />
                {footer}
            </>
        );
    }
    return (
        <>
            {banner}
            {/* table-fixed, not auto: under auto layout one long company name
                sets its column's min-content and widens the table past the
                panel, which is what put a horizontal scrollbar under the list
                (issue #461). So every column carries a width and every cell
                clips; content that overflows a cell still extends the scroll
                container. */}
            <table className="w-full table-fixed text-left">
                <thead className="sticky top-0 bg-white z-[1]">
                    <tr className="border-b border-slate-200">
                        <th className="pl-5 pr-2 py-2 w-11">
                            <Checkbox
                                checked={isSelectedAll}
                                onChange={onToggleAll}
                            />
                        </th>
                        {columns.map((col) => (
                            <Th key={col.id} col={col} sort={sort} onSort={onSort} />
                        ))}
                        <th aria-label="Actions" className={campaign ? "w-16 sm:w-[112px]" : "w-[76px]"}></th>
                    </tr>
                </thead>
                <tbody>
                    {contacts.map((c) => {
                        const isSel = isRowSelected(c.id);
                        const name =
                            (c.first_name || c.last_name)
                                ? `${c.first_name ?? ""} ${c.last_name ?? ""}`.trim()
                                : c.email;
                        // In the campaign Leads view, terminal leads (replied /
                        // bounced / unsubscribed) are "already processed" — render
                        // them muted so the eye lands on what's still in flight.
                        const lead = c.campaign_lead;
                        const processed =
                            embedded &&
                            !!lead &&
                            (lead.status === "replied" ||
                                lead.status === "bounced" ||
                                lead.status === "unsubscribed");
                        // A lead routing will never offer again cannot be
                        // held: pausing it would report success and change
                        // nothing on the row.
                        const terminal =
                            processed ||
                            (!!lead &&
                                (lead.status === "failed" ||
                                    lead.status === "completed" ||
                                    lead.status === "undeliverable" ||
                                    lead.status === "skipped"));
                        const isActiveLead = embedded && lead?.status === "active";
                        return (
                            <tr
                                key={c.id}
                                onClick={() => onRowClick(c.id)}
                                className={`group h-11 transition-colors cursor-pointer border-b border-slate-200/60 ${
                                    isSel
                                        ? "bg-sky-50/60"
                                        : isActiveLead
                                            ? "bg-sky-50/40 hover:bg-sky-50/70"
                                            : processed
                                                ? "bg-slate-50/40 hover:bg-slate-50/80"
                                                : "hover:bg-slate-50/80"
                                }`}
                            >
                                <td
                                    className="pl-5 pr-2"
                                    onClick={(e) => e.stopPropagation()}
                                >
                                    <Checkbox
                                        checked={isSel}
                                        onChange={() => onToggle(c.id, !isSel)}
                                    />
                                </td>
                                {columns.map((col) => (
                                    <td
                                        key={col.id}
                                        className={`px-3 overflow-hidden ${columnClass(col)} ${col.cellClassName ?? ""}`}
                                    >
                                        {col.cell({ c, lead, processed: !!processed, embedded: !!embedded })}
                                        {campaign && col.id === "name" && lead?.external_reply && (
                                            <div className="my-1 w-fit max-w-full" onClick={(event) => event.stopPropagation()}>
                                                <ExternalReplyButton campaign={campaign} ids={[c.id]} name={name}
                                                    reply={lead.external_reply} readOnly={!onPauseLead} />
                                            </div>
                                        )}
                                    </td>
                                ))}
                                <td className="px-1" onClick={(e) => e.stopPropagation()}>
                                    <div className={`items-center justify-end gap-0.5 md:[&>button]:opacity-0 md:group-hover:[&>button]:opacity-100 md:focus-within:[&>button]:opacity-100 ${campaign ? "grid grid-cols-2 sm:flex" : "flex"}`}>
                                        {campaign && onPauseLead && !lead?.external_reply && (
                                            <div className="flex justify-center">
                                                <ExternalReplyButton campaign={campaign} ids={[c.id]} name={name} compact />
                                            </div>
                                        )}
                                        {lead?.hold ? (
                                            onResumeLead &&
                                            canLiftHold(lead.hold.source) && (
                                                <button
                                                    type="button"
                                                    aria-label={lead.hold.source === "review" ? "Approve lead" : "Resume lead"}
                                                    title={`${holdSummary(lead.hold)}. ${lead.hold.source === "review" ? "Approve now" : "Resume now"}`}
                                                    onClick={() => onResumeLead(c.id, lead.hold?.source)}
                                                    className="size-6 rounded text-violet-500 hover:text-violet-700 hover:bg-violet-50 flex items-center justify-center transition-colors"
                                                >
                                                    <PlayIcon className="w-3 h-3" />
                                                </button>
                                            )
                                        ) : onPauseLead && !terminal ? (
                                            <button
                                                type="button"
                                                aria-label="Pause lead"
                                                title="Pause this lead until a date, without unsubscribing them"
                                                onClick={() => onPauseLead(c.id, name)}
                                                className="size-6 rounded text-slate-400 hover:text-violet-600 hover:bg-violet-50 flex items-center justify-center transition-colors"
                                            >
                                                <PauseIcon className="w-3 h-3" />
                                            </button>
                                        ) : null}
                                        {onRemoveFromCampaign ? (
                                            <button
                                                type="button"
                                                aria-label="Remove from campaign"
                                                onClick={() => onRemoveFromCampaign(c.id)}
                                                className="size-6 rounded text-slate-400 hover:text-amber-600 hover:bg-amber-50 flex items-center justify-center transition-colors"
                                            >
                                                <UserMinusIcon className="w-3 h-3" />
                                            </button>
                                        ) : (
                                            <button
                                                type="button"
                                                aria-label="Delete contact"
                                                onClick={() => onDelete(c.id)}
                                                className="size-6 rounded text-slate-400 hover:text-red-600 hover:bg-red-50 flex items-center justify-center transition-colors"
                                            >
                                                <TrashIcon className="w-3 h-3" />
                                            </button>
                                        )}
                                        <button
                                            type="button"
                                            aria-label="Contact details"
                                            onClick={() => onRowClick(c.id, "details")}
                                            className="size-6 rounded text-slate-400 hover:text-slate-900 hover:bg-slate-100 flex items-center justify-center transition-colors"
                                        >
                                            <MoreHorizontalIcon className="w-3 h-3" />
                                        </button>
                                    </div>
                                </td>
                            </tr>
                        );
                    })}
                </tbody>
            </table>
            {footer}
        </>
    );
}

// A header cell. A sortable column's header is the sort control: the arrow
// shows on hover, and stays while the column is the active sort.
function Th({ col, sort, onSort }: { col: ContactColumn; sort: ViewSortState; onSort: (col: ContactColumn) => void }) {
    const base = `px-3 py-2 text-[10px] font-medium text-slate-400 uppercase tracking-[0.14em] truncate ${columnClass(col)}`;
    const content = col.header ?? col.label;
    if (!col.sortKey) return <th className={base}>{content}</th>;
    const active = sort.by === col.sortKey;
    const Dir = sort.reverse ? ArrowUpIcon : ArrowDownIcon;
    return (
        <th className={base} aria-sort={active ? (sort.reverse ? "ascending" : "descending") : "none"}>
            <button
                type="button"
                onClick={() => onSort(col)}
                title={`Sort by ${col.label}`}
                className={`group/th inline-flex items-center gap-1 max-w-full uppercase tracking-[0.14em] hover:text-slate-700 transition-colors ${
                    active ? "text-slate-700" : ""
                } ${col.align === "right" ? "flex-row-reverse" : ""}`}
            >
                <span className="truncate">{content}</span>
                <Dir className={`w-3 h-3 shrink-0 ${active ? "" : "opacity-0 group-hover/th:opacity-60"}`} aria-hidden />
            </button>
        </th>
    );
}

// Compact campaign-state strip above the Leads list: a segmented bar + per-state
// counts, so you can see at a glance how the campaign is processing its leads.
//
// The numbers come from the server's campaign-wide `lead_counts` whenever it is
// there. Counting the loaded rows instead made the strip lie on any campaign
// past one page: a campaign of 57 leads showed "Queued 50, Done 0" purely
// because those were the 50 rows on screen (issue #189). The loaded-row count
// stays as the fallback so the strip is never blank on first paint.
function LeadProgressStrip({
    contacts,
    total,
    hasMore,
    serverCounts,
    leadStatus,
    engagement,
    onLeadStatus,
    onEngagement,
}: {
    contacts?: { campaign_lead?: ContactCampaignProgress | null }[];
    total?: number;
    hasMore: boolean;
    serverCounts?: CampaignLeadCounts;
    leadStatus?: LeadStatus;
    engagement?: LeadEngagement;
    onLeadStatus: (s: LeadStatus) => void;
    onEngagement: (e: LeadEngagement) => void;
}) {
    const counts = React.useMemo(() => {
        if (serverCounts) {
            return {
                pending: serverCounts.queued,
                active: serverCounts.processing,
                completed: serverCounts.completed,
                replied: serverCounts.replied,
                bounced: serverCounts.bounced,
                failed: serverCounts.failed,
                unsubscribed: serverCounts.unsubscribed,
                paused: serverCounts.paused ?? 0,
                undeliverable: serverCounts.undeliverable ?? 0,
                skipped: serverCounts.skipped ?? 0,
            } satisfies Record<LeadStatus, number>;
        }
        const c: Record<LeadStatus, number> = {
            pending: 0,
            active: 0,
            completed: 0,
            replied: 0,
            bounced: 0,
            failed: 0,
            unsubscribed: 0,
            paused: 0,
            undeliverable: 0,
            skipped: 0,
        };
        for (const ct of contacts ?? []) c[ct.campaign_lead?.status ?? "pending"]++;
        return c;
    }, [contacts, serverCounts]);

    const loaded = contacts?.length ?? 0;
    // Stay mounted while a chip filter is active, or an empty scope would
    // take the only control that clears it off the screen.
    if (loaded === 0 && !leadStatus && !engagement && !(serverCounts && serverCounts.total > 0)) return null;
    // The bar's segments are shares of whatever the counts cover.
    const barTotal = serverCounts ? Math.max(serverCounts.total, 1) : loaded;
    const status = (key: LeadStatus) => ({
        n: contacts ? counts[key] : undefined,
        active: leadStatus === key,
        onClick: () => onLeadStatus(key),
    });
    const engaged = (key: LeadEngagement) => ({
        active: engagement === key,
        onClick: () => onEngagement(key),
    });
    // Engagement totals only exist server-side; the fallback row count would
    // lie past one page, so the chips carry no number until they arrive.
    const eng = serverCounts
        ? {
              opened: serverCounts.opened,
              notOpened: Math.max(serverCounts.contacted - serverCounts.opened, 0),
              clicked: serverCounts.clicked,
              notClicked: Math.max(serverCounts.contacted - serverCounts.clicked, 0),
              replied: serverCounts.replied_any,
              notReplied: Math.max(serverCounts.contacted - serverCounts.replied_any, 0),
          }
        : undefined;

    const segs: { key: LeadStatus; color: string }[] = [
        { key: "active", color: "bg-sky-500" },
        { key: "completed", color: "bg-indigo-500" },
        { key: "replied", color: "bg-emerald-500" },
        { key: "pending", color: "bg-slate-300" },
        { key: "bounced", color: "bg-rose-400" },
        { key: "failed", color: "bg-rose-500" },
        { key: "paused", color: "bg-violet-400" },
        { key: "unsubscribed", color: "bg-slate-200" },
        { key: "undeliverable", color: "bg-amber-500" },
        { key: "skipped", color: "bg-slate-200" },
    ];

    return (
        <div className="px-5 py-2.5 border-b border-slate-200/60 flex items-center gap-x-4 gap-y-2 flex-wrap">
            <div className="flex-1 min-w-[160px] max-w-[360px]">
                <div className="flex h-1.5 w-full overflow-hidden rounded-full bg-slate-100">
                    {segs.map((s) =>
                        counts[s.key] ? (
                            <div
                                key={s.key}
                                className={`${s.color} transition-[width] duration-500 ease-out`}
                                style={{ width: `${(counts[s.key] / barTotal) * 100}%` }}
                            />
                        ) : null,
                    )}
                </div>
            </div>
            <div className="flex items-center gap-2 text-[11px] flex-wrap">
                <StripChip dot="bg-sky-500" label="Processing" loader={counts.active > 0} {...status("active")} />
                <StripChip dot="bg-indigo-500" label="Done" {...status("completed")} />
                <StripChip dot="bg-emerald-500" label="Replied" {...status("replied")} />
                <StripChip dot="bg-slate-300" label="Queued" {...status("pending")} />
                <StripChip dot="bg-rose-400" label="Bounced" {...status("bounced")} />
                {(counts.failed > 0 || leadStatus === "failed") && (
                    <StripChip dot="bg-rose-500" label="Failed" {...status("failed")} />
                )}
                {(counts.paused > 0 || leadStatus === "paused") && (
                    <StripChip dot="bg-violet-400" label="Paused" {...status("paused")} />
                )}
                {(counts.undeliverable > 0 || leadStatus === "undeliverable") && (
                    <StripChip dot="bg-amber-500" label="Undeliverable" {...status("undeliverable")} />
                )}
                {(counts.skipped > 0 || leadStatus === "skipped") && (
                    <StripChip dot="bg-slate-300" label="Skipped" {...status("skipped")} />
                )}
                <StripChip dot="bg-slate-300" label="Unsub" {...status("unsubscribed")} />
                <span className="h-4 w-px bg-slate-200 mx-0.5" aria-hidden />
                <StripChip Icon={MailOpenIcon} label="Opened" n={eng?.opened} {...engaged("opened")} />
                <StripChip Icon={MailOpenIcon} label="Not opened" n={eng?.notOpened} {...engaged("not_opened")} />
                <StripChip Icon={MousePointerClickIcon} label="Clicked" n={eng?.clicked} {...engaged("clicked")} />
                <StripChip Icon={MousePointerClickIcon} label="Not clicked" n={eng?.notClicked} {...engaged("not_clicked")} />
                <StripChip Icon={CornerUpLeftIcon} label="Replied" n={eng?.replied} {...engaged("replied")} />
                <StripChip Icon={CornerUpLeftIcon} label="Not replied" n={eng?.notReplied} {...engaged("not_replied")} />
            </div>
            <div className="ml-auto flex items-center gap-2 text-[10.5px] text-slate-400 tabular-nums">
                {counts.active > 0 && (
                    <span className="inline-flex items-center gap-1 text-emerald-600 font-medium">
                        <span className="relative flex size-1.5">
                            <span className="absolute inline-flex h-full w-full rounded-full bg-emerald-500 opacity-60 animate-ping" />
                            <span className="relative inline-flex size-1.5 rounded-full bg-emerald-500" />
                        </span>
                        Live
                    </span>
                )}
                {total !== undefined && (
                    <span>{hasMore ? `${loaded} of ${total} loaded` : `${total} lead${total === 1 ? "" : "s"}`}</span>
                )}
            </div>
        </div>
    );
}

// A scope chip: click toggles that scope as the server filter. Status chips
// carry a colour dot, engagement chips a lucide icon; `n` is omitted while the
// server total is not known yet.
function StripChip({
    dot,
    Icon,
    label,
    n,
    loader = false,
    active = false,
    onClick,
}: {
    dot?: string;
    Icon?: typeof MailOpenIcon;
    label: string;
    n?: number;
    loader?: boolean;
    active?: boolean;
    onClick: () => void;
}) {
    return (
        <button
            type="button"
            aria-pressed={active}
            onClick={onClick}
            className={`inline-flex items-center gap-1.5 h-6 px-1.5 -mx-0.5 rounded-md border transition-colors ${
                active
                    ? "border-sky-200 bg-sky-50 text-sky-700"
                    : "border-transparent hover:bg-slate-100 text-slate-500"
            }`}
        >
            {loader ? (
                <span className="campaign-grid text-sky-600" aria-hidden />
            ) : Icon ? (
                <Icon className={`w-3 h-3 ${active ? "text-sky-600" : "text-slate-400"}`} />
            ) : (
                <span className={`size-1.5 rounded-full ${dot}`} />
            )}
            <span className={active ? "text-sky-700" : "text-slate-500"}>{label}</span>
            {n !== undefined && (
                <span className={`font-mono tabular-nums ${active ? "text-sky-800" : "text-slate-900"}`}>{n}</span>
            )}
        </button>
    );
}

// deletePrompt words the confirm so a 12,000-row select-all does not read the
// same as three ticked rows.
function deletePrompt(count: number): string {
    if (count === 1) return "Delete this contact? It is removed from every campaign and segment it belongs to.";
    return `Delete ${count.toLocaleString()} contacts? They are removed from every campaign and segment they belong to. This cannot be undone.`;
}

// The bridge between "every row on screen" and "every row that matches". The
// table only ever holds the pages it has loaded, so ticking the header can
// never mean the whole filtered set on its own; this says what is selected and
// offers the rest in one click.
function SelectAllBanner({
    noun,
    selectAll,
    count,
    loadedCount,
    total,
    canSelectAllMatching,
    onSelectAllMatching,
    onClear,
}: {
    noun: string;
    selectAll: boolean;
    count: number;
    loadedCount: number;
    total: number;
    canSelectAllMatching: boolean;
    onSelectAllMatching: () => void;
    onClear: () => void;
}) {
    if (!selectAll && !canSelectAllMatching) return null;
    const plural = (n: number) => (n === 1 ? noun : `${noun}s`);
    return (
        <div className="px-5 py-2 bg-sky-50/70 border-b border-sky-100 text-[12px] text-sky-900 flex flex-wrap items-center justify-center gap-x-1.5 gap-y-1 text-center">
            {selectAll ? (
                <>
                    <span>
                        All <span className="font-medium">{count.toLocaleString()}</span> {plural(count)} matching this
                        view are selected.
                    </span>
                    <button
                        type="button"
                        onClick={onClear}
                        className="font-medium underline underline-offset-2 hover:text-sky-700"
                    >
                        Clear selection
                    </button>
                </>
            ) : (
                <>
                    <span>
                        The <span className="font-medium">{loadedCount.toLocaleString()}</span> {plural(loadedCount)} loaded
                        here are selected.
                    </span>
                    <button
                        type="button"
                        onClick={onSelectAllMatching}
                        className="font-medium underline underline-offset-2 hover:text-sky-700"
                    >
                        Select all {total.toLocaleString()} matching
                    </button>
                </>
            )}
        </div>
    );
}

function SelectionBar({
    count,
    deleting,
    pushTargets,
    pushing,
    onPush,
    apolloTargets,
    enriching,
    onEnrich,
    onBulkEdit,
    onResearch,
    researching,
    onVerify,
    onMarkDeliverable,
    verifying,
    onDelete,
    onClear,
    selection,
    segment,
    onExclude,
    excluding,
    campaign,
    canMarkReply,
    onRemoveFromCampaign,
    removing,
}: {
    count: number;
    deleting: boolean;
    pushTargets: IntegrationConnection[];
    pushing: boolean;
    onPush: (connectionId: string, providerLabel: string) => void;
    apolloTargets: IntegrationConnection[];
    enriching: boolean;
    onEnrich: (connectionId: string, overwrite: boolean) => void;
    onBulkEdit: () => void;
    onResearch: () => void;
    researching: boolean;
    onVerify: () => void;
    onMarkDeliverable: () => void;
    verifying: boolean;
    onDelete: () => void;
    onClear: () => void;
    selection: ContactSelection;
    segment?: { id: string; name: string };
    onExclude: () => void;
    excluding: boolean;
    campaign?: MiniCampaign;
    canMarkReply?: boolean;
    onRemoveFromCampaign?: () => void;
    removing?: boolean;
}) {
    if (count === 0) return null;
    return (
        // Fixed, not absolute. On a campaign's Leads tab this sits inside a
        // wrapper that grows with the table, so an absolutely positioned bar
        // parked itself at the bottom of the whole list: selecting rows
        // appeared to do nothing until you scrolled past every lead.
        <div className="fixed bottom-4 left-1/2 -translate-x-1/2 z-30 flex items-center max-w-[calc(100vw-16px)] flex-wrap justify-center w-max gap-1.5 rounded-md border border-slate-200 bg-white shadow-[0_6px_20px_-4px_rgba(15,23,42,0.12),0_2px_4px_rgba(15,23,42,0.04)] px-2 py-1.5">
            <div className="inline-flex items-center gap-1.5 px-2 h-7 rounded bg-sky-50 text-sky-700 text-[12px] font-medium">
                <CheckIcon className="w-3 h-3" />
                <span>{count.toLocaleString()} selected</span>
            </div>
            {pushTargets.length > 0 && (
                <PopoverMenu side="top" align="center">
                    <PopoverMenuTrigger asChild>
                        <button
                            type="button"
                            disabled={pushing}
                            className="h-7 px-2.5 rounded text-[12px] text-slate-700 hover:text-slate-900 hover:bg-slate-100 font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
                        >
                            {pushing ? (
                                <Loader2Icon className="w-3 h-3 animate-spin" />
                            ) : (
                                <CableIcon className="w-3 h-3" />
                            )}
                            <span className="hidden sm:inline">Push to CRM</span>
                        </button>
                    </PopoverMenuTrigger>
                    <PopoverMenuContent>
                        <PopoverMenuLabel>Push {count.toLocaleString()} to</PopoverMenuLabel>
                        {pushTargets.map((t) => {
                            const label = PROVIDER_LABELS[t.provider];
                            const custom = t.label && t.label.toLowerCase() !== t.provider ? ` · ${t.label}` : "";
                            return (
                                <PopoverMenuItem key={t.id} onSelect={() => onPush(t.id, label)}>
                                    {label}
                                    {custom}
                                </PopoverMenuItem>
                            );
                        })}
                    </PopoverMenuContent>
                </PopoverMenu>
            )}
            {apolloTargets.length > 0 && (
                <PopoverMenu side="top" align="center">
                    <PopoverMenuTrigger asChild>
                        <button
                            type="button"
                            disabled={enriching}
                            className="h-7 px-2.5 rounded text-[12px] text-slate-700 hover:text-slate-900 hover:bg-slate-100 font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
                        >
                            {enriching ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <DatabaseZapIcon className="w-3 h-3" />}
                            <span className="hidden sm:inline">Enrich</span>
                        </button>
                    </PopoverMenuTrigger>
                    <PopoverMenuContent>
                        <PopoverMenuLabel>Enrich {count.toLocaleString()} with Apollo</PopoverMenuLabel>
                        {apolloTargets.map((t) => {
                            const custom = apolloTargets.length > 1 ? ` · ${t.label}` : "";
                            return (
                                <React.Fragment key={t.id}>
                                    <PopoverMenuItem onSelect={() => onEnrich(t.id, false)}>Fill empty fields{custom}</PopoverMenuItem>
                                    <PopoverMenuItem onSelect={() => onEnrich(t.id, true)}>Replace with Apollo data{custom}</PopoverMenuItem>
                                </React.Fragment>
                            );
                        })}
                    </PopoverMenuContent>
                </PopoverMenu>
            )}
            <button
                type="button"
                onClick={onBulkEdit}
                className="h-7 px-2.5 rounded text-[12px] text-slate-700 hover:text-slate-900 hover:bg-slate-100 font-medium transition-colors"
            >
                Edit
            </button>
            {campaign && canMarkReply && (
                selection.all || count > 500 ? (
                    <span className="text-[11px] text-slate-500">Select up to 500 individual leads to mark replies</span>
                ) : (
                    <ExternalReplyButton campaign={campaign} ids={selection.contacts}
                        name={count === 1 ? "1 selected lead" : `${count} selected leads`} onDone={onClear} />
                )
            )}
            <AddToSegmentMenu selection={selection} count={count} onDone={onClear} />
            {segment && (
                <button
                    type="button"
                    onClick={onExclude}
                    disabled={excluding}
                    className="h-7 px-2.5 rounded text-[12px] text-amber-700 hover:text-white hover:bg-amber-600 font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
                >
                    {excluding ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <XIcon className="w-3 h-3" />}
                    <span className="hidden sm:inline">Remove from segment</span>
                </button>
            )}
            {campaign && onRemoveFromCampaign && (
                <button
                    type="button"
                    onClick={onRemoveFromCampaign}
                    disabled={removing}
                    className="h-7 px-2.5 rounded text-[12px] text-amber-700 hover:text-white hover:bg-amber-600 font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
                >
                    {removing ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <UserMinusIcon className="w-3 h-3" />}
                    <span className="hidden sm:inline">Remove from campaign</span>
                </button>
            )}
            <button
                type="button"
                onClick={onResearch}
                disabled={researching}
                className="h-7 px-2.5 rounded text-[12px] text-slate-700 hover:text-sky-700 hover:bg-sky-50 font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
            >
                {researching ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <SparklesIcon className="w-3 h-3" />}
                <span className="hidden sm:inline">Research</span>
            </button>
            <PopoverMenu side="top" align="center">
                <PopoverMenuTrigger asChild>
                    <button
                        type="button"
                        disabled={verifying}
                        className="h-7 px-2.5 rounded text-[12px] text-slate-700 hover:text-emerald-700 hover:bg-emerald-50 font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
                    >
                        {verifying ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <ShieldCheckIcon className="w-3 h-3" />}
                        <span className="hidden sm:inline">Verify</span>
                    </button>
                </PopoverMenuTrigger>
                <PopoverMenuContent>
                    <PopoverMenuLabel>Address verification</PopoverMenuLabel>
                    <PopoverMenuItem onSelect={onVerify}>Re-verify {count.toLocaleString()}</PopoverMenuItem>
                    <PopoverMenuItem onSelect={onMarkDeliverable}>Mark deliverable</PopoverMenuItem>
                </PopoverMenuContent>
            </PopoverMenu>
            {/* Inside a campaign the destructive action is leaving the campaign,
                not leaving the workspace — same rule as the row action, which
                shows Remove instead of Delete there. */}
            {!campaign && (
                <button
                    type="button"
                    onClick={onDelete}
                    disabled={deleting}
                    className="h-7 px-2.5 rounded text-[12px] text-red-600 hover:text-white hover:bg-red-600 font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-60"
                >
                    {deleting ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <TrashIcon className="w-3 h-3" />}
                    <span className="hidden sm:inline">Delete</span>
                </button>
            )}
            <div className="h-4 w-px bg-slate-200" />
            <button
                type="button"
                onClick={onClear}
                className="h-7 px-2.5 rounded text-[12px] text-slate-500 hover:text-slate-900 transition-colors"
            >
                Clear
            </button>
        </div>
    );
}
