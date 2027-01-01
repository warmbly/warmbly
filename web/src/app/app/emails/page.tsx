import { RiFireLine, RiMoreLine } from "@remixicon/react";
import React, { useCallback, useEffect, useMemo, useRef } from "react";
import useBrowseState from "@/hooks/useBrowseState";
import { browseString, mailboxSort, mailboxTab, type MailboxTab } from "@/lib/browse-accounts-analytics";
import { useSearchParams } from "@/hooks/useSearchParams";
import useMailboxTagFilter from "@/hooks/useMailboxTagFilter";
import groupMailboxes from "@/lib/groupMailboxes";
import { utcToday } from "@/lib/campaignPeriod";
import { cloudStandingUnavailable as cloudHealthUnavailable, mailboxColdActivity, reputationOnlyWarning } from "@/lib/mailboxStatus";
import { sendPauseSummary } from "@/lib/sendPause";
import { useAppStore } from "@/stores/useAppStore";
import toast from "react-hot-toast/headless";
import { useQueryClient } from "@tanstack/react-query";
import { useVirtualizer } from "@tanstack/react-virtual";
import useEmails from "@/lib/api/hooks/app/emails/useEmails";
import { NoAccess } from "@/components/layout/NoAccess";
import { useAccessRestricted, usePermission } from "@/hooks/usePermission";
import { usePoolLinkInstances } from "@/lib/api/hooks/app/cloudlink/useCloudLink";
import { diagnosticSendingAllowed, diagnosticWarmupActive, START_WARMUP_NOTICE } from "@/lib/diagnosticParticipation";
import useAccountStatuses from "@/lib/api/hooks/app/analytics/useAccountStatuses";
import useFeatureStatus from "@/lib/api/hooks/app/subscription/useFeatureStatus";
import { bulkRemoveEmails, bulkSwitchEmails, bulkWarmupEmails, type BulkMailboxResult } from "@/lib/api/client/app/emails/bulkMailboxes";
import { switchOffPrompt } from "@/components/app/emails/useMailboxSwitch";
import useMailboxRowActions, { type MailboxRowActions } from "@/components/app/emails/useMailboxRowActions";
import invalidateAfterMailboxRemoval from "@/lib/api/hooks/app/emails/invalidateAfterMailboxRemoval";
import { useUserProfile } from "@/hooks/context/user";
import { useConfirm } from "@/hooks/context/confirm";
import InboxDetails from "@/components/app/emails/InboxDetails";
import WarmupCoverageNotice from "@/components/app/emails/WarmupCoverageNotice";
import CloudPoolBanner from "@/components/app/emails/CloudPoolBanner";
import StartScreen from "@/components/app/emails/StartScreen";
import CloudPathsPanel from "@/components/app/emails/CloudPathsPanel";
import useCloudPool from "@/hooks/useCloudPool";
import useAuthConfig from "@/lib/api/hooks/auth/useAuthConfig";
import { cloudMailboxPickerOpened } from "@/lib/cloudMailboxConnect";
import { providerSupported } from "@/app/app/settings/warmbly-cloud/providers";
import { CloudIcon, Link2Icon, MailCheckIcon } from "lucide-react";
import ConnectLinksDialog from "@/components/app/emails/connect-links/ConnectLinksDialog";
import { PlacementRateBadge } from "@/components/app/placement/PlacementCharts";
import type { CloudLinkMailboxRow } from "@/lib/api/models/app/cloudlink/CloudLink";
import { cloudLinkScope, invalidateWarmupReports } from "@/lib/api/hooks/app/cloudlink/warmupReports";
import { cloudReportMissing, resolveMailboxWarmup, warmupActivityLabel, warmupUnknown, type MailboxWarmup, type WarmupSource } from "@/lib/mailboxWarmup";
import { cloudSendFailure } from "@/lib/cloudWarmup";
import buildError from "@/lib/helper/buildError";
import type { AppError } from "@/lib/api/client/normalizeError";
import BulkWarmupDialog from "@/components/app/emails/BulkWarmupDialog";
import { warmupDaysLabel } from "@/lib/warmupSchedule";
import BulkTagPopover from "@/components/app/emails/BulkTagPopover";
import BulkSignatureDialog from "@/components/app/emails/BulkSignatureDialog";
import BulkPhotoButton from "@/components/app/store/BulkPhotoButton";
import MailboxImportsMenu from "@/components/app/emails/import/MailboxImportsMenu";
import { useCompleteGraphKitLink } from "@/lib/api/hooks/app/emails/useMailboxVendors";
import { setAddEmailIntent } from "@/lib/addEmailIntent";
import MailboxSourceChip from "@/components/app/emails/MailboxSourceChip";
import { PartnerEnablementChip } from "@/components/app/emails/PartnerEnablement";
import ProviderLogo from "@/components/app/emails/ProviderLogo";
import SigninMigrationBanner, { SigninRetiringChip } from "@/components/app/emails/migration/SigninMigrationBanner";
import SigninMigrationDialog from "@/components/app/emails/migration/SigninMigrationDialog";
import { useSigninMigration } from "@/lib/api/hooks/app/emails/useMailboxGrants";
import { mailboxBrand, mailboxSource } from "@/lib/mailboxSource";
import { purchaseState } from "@/lib/buy/purchased";
import type Tag from "@/lib/api/models/app/Tag";
import type Inbox from "@/lib/api/models/app/emails/Inbox";
import type AccountStatus from "@/lib/api/models/app/analytics/AccountStatus";
import {
    ActivityIcon,
    AlertTriangleIcon,
    ArrowDownIcon,
    ArrowUpIcon,
    CheckIcon,
    CircleSlashIcon,
    PauseCircleIcon,
    FilterIcon,
    FlameIcon,
    GaugeIcon,
    GlobeIcon,
    Loader2Icon,
    MoonIcon,
    PauseIcon,
    PenLineIcon,
    PlayIcon,
    PlusIcon,
    PowerIcon,
    PowerOffIcon,
    RotateCcwIcon,
    SendIcon,
    Settings2Icon,
    Trash2Icon,
    CalendarXIcon,
    UnplugIcon,
    XIcon,
    type LucideIcon,
} from "lucide-react";
import { Dash, InfoHeader } from "@/components/app/contacts/cells";
import { SearchInput } from "@/components/ui/field";
import AnimatedNumber from "@/components/ui/AnimatedNumber";
import {
    PopoverMenu,
    PopoverMenuContent,
    PopoverMenuItem,
    PopoverMenuLabel,
    PopoverMenuSeparator,
    PopoverMenuTrigger,
    SelectButton,
} from "@/components/ui/popover-menu";
import {
    EmptyBlock,
    Page,
    PageBody,
    PageTopbar,
    SectionBar,
    TopbarAction,
} from "@/components/layout/Page";
import AccountsTrendStrip, { type WarmupToday } from "@/components/app/emails/AccountsTrendStrip";

const DefaultFolder = {
    title: "All accounts",
    color: "#c4c8cf",
} as Tag;
const NO_TAGS: Tag[] = [];

// One mailbox status count in the list header; a zero fades, an alert count turns amber.
function StatusCount({ label, dot, count, pending, alert = false, detail }: { label: string; dot: string; count: number; pending?: string; alert?: boolean; detail?: string }) {
    const zero = pending === undefined && count === 0;
    const alerting = pending === undefined && alert && count > 0;
    return (
        <span className={cn("inline-flex items-center gap-1.5 text-[11.5px] whitespace-nowrap", alerting ? "text-amber-700" : "text-slate-500")}>
            <span className={cn("size-1.5 rounded-full", zero ? "bg-slate-300" : dot)} />
            <span>{label}</span>
            <span className={cn("tabular-nums font-medium", pending !== undefined ? "text-slate-400 font-normal" : alerting ? "text-amber-700" : zero ? "text-slate-400" : "text-slate-900")}>
                {pending ?? <AnimatedNumber value={count} />}
            </span>
            {detail && pending === undefined && <span className="text-slate-400">{detail}</span>}
        </span>
    );
}

/* ── health helpers ───────────────────────────────── */

// Rank used to detect when a mailbox's health worsens between refreshes, so we
// can proactively toast the user (continuous health reporting).
const HEALTH_RANK: Record<string, number> = { healthy: 0, warning: 1, error: 2 };
const LAST_REPORTED_ISSUE_MS = 5 * 60_000;

function dailyUsageOn(status: AccountStatus | undefined, day: string) {
    return status?.daily_usage?.date === day ? status.daily_usage : undefined;
}

function healthTone(status?: AccountStatus): { dot: string; text: string; label: string; pulse: boolean } {
    const h = status?.health;
    if (!h) return { dot: "bg-slate-300", text: "text-slate-500", label: "—", pulse: false };
    if (h.status === "healthy") return { dot: "bg-emerald-500", text: "text-emerald-700", label: `Healthy ${h.score}`, pulse: false };
    if (h.status === "warning") return { dot: "bg-amber-500", text: "text-amber-600", label: `At risk ${h.score}`, pulse: true };
    return { dot: "bg-rose-500", text: "text-rose-600", label: `Issue ${h.score}`, pulse: true };
}

import AdvisorRowFlag from "@/components/app/advisor/AdvisorRowFlag";
import AdvisorSummaryBar from "@/components/app/advisor/AdvisorSummaryBar";
import { useAdvisorEntityIndex } from "@/lib/api/hooks/app/advisor/useAdvisor";
import type { AdvisorFinding } from "@/lib/api/models/app/advisor/Advisor";
import { Checkbox } from "@/components/ui/checkbox";
import { cn, labelInk } from "@/lib/utils";
import { nextSlotLabel } from "@/lib/helper/nextSlot";
import { AddAccountMenu, BuyMailboxesButton } from "@/components/app/store/BuyEntry";
import { MailboxesOrdersLink } from "@/components/app/store/StoreLinks";
import { addMailboxesCopy } from "@/components/app/store/addMailboxesCopy";
import usePartnerManaged from "@/hooks/usePartnerManaged";
import useWorkspaceWritable from "@/hooks/useWorkspaceWritable";
import { useStoreEnabled } from "@/lib/api/hooks/app/store/useStore";

export default function AddressesPage() {
    const p = useUserProfile();
    const confirm = useConfirm();
    const canView = usePermission("MANAGE_EMAILS");

    const [query, setQuery] = useBrowseState("emails.search", "", browseString);
    const organizationID = useAppStore((state) => state.currentOrganization?.id ?? "personal");
    const [tag, setTag] = useMailboxTagFilter(`${p.user.id}:${organizationID}`, p.user.tags);
    const emailsData = useEmails({ query, tag });
    const [selected, setSelected] = React.useState<string[]>([]);
    const [view, setView] = React.useState<string>("");
    const [viewTab, setViewTab] = React.useState<MailboxTab | undefined>();
    const [tabIntentKey, setTabIntentKey] = React.useState(0);
    const consumeTabIntent = React.useCallback(() => setViewTab(undefined), []);
    const [removing, setRemoving] = React.useState(false);
    const [bulkStart, setBulkStart] = React.useState<string[] | null>(null);
    const [bulkSignature, setBulkSignature] = React.useState(false);
    const [inviteOpen, setInviteOpen] = React.useState(false);
    const [searchParams, setSearchParams] = useSearchParams();
    const queryClient = useQueryClient();

    // Mailboxes on the retiring per-mailbox Google sign-in, and where each one's domain moves.
    const migration = useSigninMigration(canView);
    const retiringDomain = useMemo(() => {
        const m = new Map<string, string>();
        for (const g of migration.data?.data ?? []) for (const b of g.mailboxes) m.set(b.id, g.domain);
        return m;
    }, [migration.data]);
    const [migrationOpen, setMigrationOpen] = React.useState(false);
    const [migrationFocus, setMigrationFocus] = React.useState<string | null>(null);
    const openMigration = useCallback((domain: string | null = null) => {
        setMigrationFocus(domain);
        setMigrationOpen(true);
    }, []);

    // Warmup is a paid/trial feature; gate the start controls when the org
    // isn't entitled. Treat unknown (still loading) as allowed — the backend
    // is the real enforcement point.
    const featureStatus = useFeatureStatus();
    const canWarmup = featureStatus.data?.can_use_warmup !== false;

    // Self-hosted instances can hand warmup to the Warmbly pool; the banner,
    // row badges and menu items below key off this.
    const cloud = useCloudPool();
    const { connected: cloudConnected, rowFor: cloudRowFor, unavailable: cloudUnavailable } = cloud;
    const authConfig = useAuthConfig();
    const authConfigLoading = authConfig.isLoading;
    const linkedInstances = usePoolLinkInstances(canView && authConfig.data?.self_hosted === false);
    const restricted = useAccessRestricted();
    const storeOn = useStoreEnabled(canView).selling;
    const emptyCopy = addMailboxesCopy({ partner: usePartnerManaged(), storeOn, writable: useWorkspaceWritable().writable });

    // One query for the whole surface; each row reads its own advice out of the
    // index rather than asking for it.
    const advisor = useAdvisorEntityIndex("emails");

    // Live health for every loaded row, asked for by the visible mailbox ids
    // (in bounded chunks) rather than an inventory-wide walk. The realtime layer
    // already invalidates ["analytics","accounts",…] on warmup/account events.
    const visibleEmailIds = useMemo(
        () => (emailsData.emails ?? []).map((e) => e.id),
        [emailsData.emails],
    );
    const cloudChecking = authConfigLoading || cloud.loading || cloud.refreshing;
    // A background refresh keeps the last answer on screen; only a first load has nothing to show yet.
    const cloudInitial = authConfigLoading || cloud.loading;
    const cloudRemovalPending = cloudChecking || authConfig.isError || cloud.unavailable;
    const statuses = useAccountStatuses(visibleEmailIds, {
        enabled: !cloudChecking,
        sourceRevision: cloud.observedAt,
    });
    // Coerce to an array defensively: a wrong-shape (non-array) response must
    // never reach a `for…of`, which would throw "{} is not iterable".
    const accountStatuses = useMemo(
        () => (!cloudInitial && Array.isArray(statuses.data) ? statuses.data : []),
        [cloudInitial, statuses.data],
    );
    const today = utcToday();
    const statusById = useMemo(() => {
        const m = new Map<string, AccountStatus>();
        for (const s of accountStatuses) m.set(s.id, s);
        return m;
    }, [accountStatuses]);
    const currentStatusIds = useMemo(
        () => new Set(statuses.observations.filter((observation) => observation.current).map(({ status }) => status.id)),
        [statuses.observations],
    );
    // One resolution per mailbox per input change; sorting and the virtualized rows read it on every scroll.
    const warmupSource = useMemo<WarmupSource>(
        () => ({ connected: cloud.connected, loading: cloud.loading, unavailable: cloud.unavailable, reportsUnavailable: cloud.reportsUnavailable, ownershipHidden: cloud.ownershipHidden, rowFor: cloud.rowFor }),
        [cloud.connected, cloud.loading, cloud.unavailable, cloud.reportsUnavailable, cloud.ownershipHidden, cloud.rowFor],
    );
    const warmupById = useMemo(() => {
        const m = new Map<string, MailboxWarmup>();
        for (const box of emailsData.emails ?? []) m.set(box.id, cachedWarmup(box, statusById.get(box.id), warmupSource));
        return m;
    }, [emailsData.emails, statusById, warmupSource]);
    const warmupFor = useCallback(
        (box: Inbox) => warmupById.get(box.id) ?? cachedWarmup(box, statusById.get(box.id), warmupSource),
        [warmupById, statusById, warmupSource],
    );
    const warmupCoverageUnknown = (emailsData.emails ?? []).some((box) => warmupUnknown(warmupFor(box)));
    const statusChecking = emailsData.isLoading || cloudInitial || statuses.isLoading || (cloudChecking && accountStatuses.length === 0 && visibleEmailIds.length > 0);
    const cloudStandingUnavailable = cloud.connected && (emailsData.emails ?? []).some((box) => {
        const row = cloud.rowFor(box.id);
        return row?.enrolled && !row.cloud?.health;
    });
    const inventoryUnavailable = !emailsData.isLoading && (emailsData.isError || emailsData.isIncomplete);
    const statusUnavailable = inventoryUnavailable || cloud.unavailable || cloudStandingUnavailable || warmupCoverageUnknown || statuses.isError || (!statusChecking && visibleEmailIds.some((id) => !statusById.has(id)));
    const [lastReportedIssues, setLastReportedIssues] = React.useState<Map<string, { status: AccountStatus; observedAt: number }>>(new Map());
    useEffect(() => {
        setLastReportedIssues((previous) => {
            const next = new Map(previous);
            const now = Date.now();
            for (const [id, issue] of next) if (now - issue.observedAt > LAST_REPORTED_ISSUE_MS) next.delete(id);
            for (const { status, observedAt, current } of statuses.observations ?? []) {
                if (!observedAt || now - observedAt > LAST_REPORTED_ISSUE_MS || observedAt < (next.get(status.id)?.observedAt ?? 0)) continue;
                if (status.errors?.length || (status.health && status.health.status !== "healthy")) {
                    next.set(status.id, { status, observedAt });
                } else if (current && !cloudChecking && !cloudUnavailable) {
                    const linked = cloudConnected ? cloudRowFor(status.id) : undefined;
                    if (!linked?.enrolled || linked.cloud?.health) next.delete(status.id);
                }
            }
            return next.size === previous.size && [...next].every(([id, value]) => previous.get(id)?.status === value.status && previous.get(id)?.observedAt === value.observedAt) ? previous : next;
        });
    }, [statuses.observations, cloudChecking, cloudUnavailable, cloudConnected, cloudRowFor]);
    useEffect(() => {
        let expiresAt = Infinity;
        for (const issue of lastReportedIssues.values()) expiresAt = Math.min(expiresAt, issue.observedAt + LAST_REPORTED_ISSUE_MS);
        if (!Number.isFinite(expiresAt)) return;
        const timeout = setTimeout(() => setLastReportedIssues((previous) => {
            const now = Date.now();
            const next = new Map([...previous].filter(([, issue]) => now - issue.observedAt <= LAST_REPORTED_ISSUE_MS));
            return next.size === previous.size ? previous : next;
        }), Math.max(0, expiresAt - Date.now()) + 1);
        return () => clearTimeout(timeout);
    }, [lastReportedIssues]);
    // Proactively notify the user when a mailbox's health drops.
    const prevHealth = useRef<Map<string, string>>(new Map());
    useEffect(() => {
        if (cloudChecking || cloudUnavailable) return;
        const prev = prevHealth.current;
        for (const { status: s, current } of statuses.observations) {
            if (!current) continue;
            const cur = s.health?.status ?? "healthy";
            const before = prev.get(s.id);
            // A reputation slowdown is on the row and recovers by itself; a toast reads as the mailbox stopping.
            if (before && (HEALTH_RANK[cur] ?? 0) > (HEALTH_RANK[before] ?? 0) && !reputationOnlyWarning(s)) {
                const reason = (!cloudHealthUnavailable(s.warmup_health) && s.warmup_health?.reason) || s.health?.issues?.[0];
                toast.error(`${s.email} health dropped to ${cur}${reason ? ` — ${reason}` : ""}`);
            }
            prev.set(s.id, cur);
        }
    }, [statuses.observations, cloudChecking, cloudUnavailable]);

    const removeSelected = () => {
        if (selected.length === 0 || removing || cloudRemovalPending) return;
        const n = selected.length;
        // Say what it does, because none of it comes back. The revocation
        // sentence is built from the providers actually selected: claiming
        // "access is revoked at the provider" over a selection containing an
        // Outlook mailbox would be untrue for that one, and Microsoft publishes
        // no way for us to remove a single app.
        const boxOf = (id: string) => emailsData.emails?.find((e) => e.id === id);
        // A purchase has no access of ours to revoke: a live one is kept, an ended one was already deleted.
        const providers = new Set(
            selected
                .filter((id) => !cloud.rowFor(id)?.managed && !boxOf(id)?.purchased)
                .map((id) => boxOf(id)?.provider)
                .filter(Boolean) as string[],
        );
        const managedNote = selected.some((id) => cloud.rowFor(id)?.managed)
            ? "Cloud-managed mailboxes stop warmup sending and receiving, but their mailbox, sign-in and history stay on Cloud."
            : "";
        const purchasedNote = selected.some((id) => { const b = boxOf(id); return !!b && purchaseState(b).kind === "live"; })
            ? "Mailboxes bought through Warmbly are kept; cancel them under Subscription in their settings instead."
            : "";
        confirm.show(
            `Remove ${n} mailbox${n > 1 ? "es" : ""}? This deletes ${n > 1 ? "their" : "its"} imported mail and warmup history on this instance. ${managedNote} ${purchasedNote} ${bulkRevocationNote(providers)} It cannot be undone. Switch ${n > 1 ? "them" : "it"} off instead to just stop sending.`,
            async () => {
                setRemoving(true);
                let failed: BulkMailboxResult[];
                try {
                    failed = (await bulkRemoveEmails(selected)).results.filter((r) => !r.ok);
                } catch (e) {
                    setRemoving(false);
                    await invalidateAfterMailboxRemoval(queryClient);
                    toast.error(buildError(e as AppError));
                    return;
                }
                await invalidateAfterMailboxRemoval(queryClient);
                setSelected([]);
                setRemoving(false);
                if (failed.length > 0) {
                    // Surface the server's reason when there is one to show: a
                    // disconnect that could not reach the machine syncing the
                    // mailbox is worth retrying, and "couldn't be removed"
                    // alone does not say so.
                    const reason = failed.length === 1 ? failed[0].message : undefined;
                    const kept = failed.filter((r) => r.code === "purchased_mailbox").length;
                    toast.error(
                        reason ||
                            (kept === failed.length
                                ? `${kept} purchased mailboxes were kept. Cancel them under Subscription in their settings.`
                                : `${failed.length} mailbox${failed.length > 1 ? "es" : ""} couldn't be removed`),
                    );
                } else toast.success(`Removed ${n} mailbox${n > 1 ? "es" : ""}`);
            },
        );
    };

    const bulkWarmup = async (action: "start" | "pause") => {
        if (selected.length === 0) return;
        const scope = cloudLinkScope(queryClient);
        const n = selected.length;
        let results: BulkMailboxResult[];
        try {
            results = (await bulkWarmupEmails(selected, action)).results;
        } catch (e) {
            // An earlier chunk may have applied before the failure.
            await queryClient.invalidateQueries({ queryKey: ["emails", "list"] });
            await invalidateWarmupReports(queryClient, scope);
            toast.error(buildError(e as AppError));
            return;
        }
        const failed = results.filter((r) => !r.ok).length;
        await queryClient.invalidateQueries({ queryKey: ["emails", "list"] });
        await invalidateWarmupReports(queryClient, scope);
        setSelected([]);
        const verb = action === "start" ? "started" : "paused";
        const seeds = results.filter((r) => !r.ok && r.code === "mailbox_is_seed").length;
        if (failed > 0 && seeds === failed) {
            toast.error(`${seeds} mailbox${seeds > 1 ? "es are placement seed inboxes" : " is a placement seed inbox"}, and seeds never warm up.`);
        } else if (failed > 0) toast.error(`${failed} mailbox${failed > 1 ? "es" : ""} couldn't be updated`);
        else toast.success(`Warmup ${verb} for ${n} mailbox${n > 1 ? "es" : ""}`);
    };

    const boxStatusById = useMemo(() => {
        const m = new Map<string, string>();
        for (const e of emailsData.emails ?? []) m.set(e.id, e.status);
        return m;
    }, [emailsData.emails]);

    // The whole mailbox on or off; warmup and the campaign hold are separate switches.
    // Only rows whose state is known are switched; the rest stay selected.
    const [switching, setSwitching] = React.useState(false);
    const bulkSwitch = (on: boolean) => {
        if (switching) return;
        const ids = selected.filter((id) => boxStatusById.get(id) === (on ? "inactive" : "active"));
        if (ids.length === 0) return;
        const n = ids.length;
        const apply = async () => {
            setSwitching(true);
            try {
                const failed = (await bulkSwitchEmails(ids, on ? "active" : "inactive")).failed;
                await queryClient.invalidateQueries({ queryKey: ["emails", "list"] });
                await queryClient.invalidateQueries({ queryKey: ["analytics", "accounts"] });
                const done = new Set(ids);
                setSelected((prev) => prev.filter((id) => !done.has(id)));
                if (failed > 0) toast.error(`${failed} mailbox${failed > 1 ? "es" : ""} couldn't be switched ${on ? "on" : "off"}`);
                else toast.success(`${n} mailbox${n > 1 ? "es" : ""} switched ${on ? "back on" : "off"}`);
            } catch (e) {
                toast.error(buildError(e as AppError));
            } finally {
                setSwitching(false);
            }
        };
        if (on) void apply();
        else confirm.show(switchOffPrompt(n > 1 ? `${n} mailboxes` : "this mailbox"), apply);
    };
    const selectedStatuses = useMemo(() => {
        const out = { on: 0, off: 0 };
        for (const id of selected) {
            const st = boxStatusById.get(id);
            if (st === "active") out.on++;
            else if (st === "inactive") out.off++;
        }
        return out;
    }, [selected, boxStatusById]);
    const selectedMailboxes = useMemo(() => {
        const ids = new Set(selected);
        return (emailsData.emails ?? []).filter((e) => ids.has(e.id));
    }, [selected, emailsData.emails]);

    const openDetail = useCallback((id: string, tab?: string) => {
        const parsed = mailboxTab.safeParse(tab);
        setViewTab(tab === undefined ? undefined : parsed.success ? parsed.data : "overview");
        setTabIntentKey((key) => key + 1);
        setView(id);
    }, []);

    // GraphKit's consent page returns with ?mailbox_link_session=…&status=…; a linked workspace opens on its mailboxes.
    const completeLink = useCompleteGraphKitLink();
    const handledLink = useRef<string | null>(null);
    useEffect(() => {
        const session = searchParams.get("mailbox_link_session");
        if (!session || handledLink.current === session) return;
        handledLink.current = session;
        const status = searchParams.get("status");
        const drop = () =>
            setSearchParams(
                (prev) => {
                    const next = new URLSearchParams(prev);
                    next.delete("mailbox_link_session");
                    next.delete("mailbox_link_account");
                    next.delete("status");
                    return next;
                },
                { replace: true },
            );
        if (status !== "linked") {
            drop();
            toast.error("GraphKit did not finish linking. Nothing was changed.");
            setAddEmailIntent({ view: "vendor" });
            p?.setAddEmail(true);
            return;
        }
        const account = searchParams.get("mailbox_link_account") ?? undefined;
        completeLink.mutate({ session_id: session, mailbox_link_account: account }, {
            onSuccess: (conn) => {
                toast.success(`Linked ${conn.label}`);
                setAddEmailIntent({ view: "vendor", vendorConnectionId: conn.id, startOnPick: true });
                p?.setAddEmail(true);
            },
            onError: (e) => toast.error(buildError(e as unknown as AppError)),
            onSettled: drop,
        });
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [searchParams]);

    // ?mailbox=<id> opens that mailbox's detail on arrival, so advisor advice
    // about one mailbox can link straight to it instead of dropping the reader
    // at the top of a list of twenty.
    useEffect(() => {
        const id = searchParams.get("mailbox");
        if (!id) return;
        openDetail(id, searchParams.get("tab") ?? "overview");
        // Consume it, or every later close would be undone by a re-render.
        setSearchParams(
            (prev) => {
                const next = new URLSearchParams(prev);
                next.delete("mailbox");
                next.delete("tab");
                return next;
            },
            { replace: true },
        );
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [searchParams]);

    const stag = useMemo(() => {
        if (!p) return DefaultFolder;
        const f = p.user.tags.find((t) => t.id === tag);
        if (!f) return DefaultFolder;
        return f;
    }, [tag, p]);

    const stats = useMemo(() => {
        const s = { total: 0, healthy: 0, warming: 0, slowed: 0, issues: 0 };
        for (const e of emailsData.emails ?? []) {
            s.total++;
            const current = statusById.get(e.id);
            if (!current) continue;
            const warming = warmupFor(e).activity === "active";
            // Watch and throttled keep warming at a slower pace, so they are not paused or failing.
            const slowed = warming && reputationOnlyWarning(current);
            if (e.status !== "active" || e.auth_state === "failing" || current.errors?.length || (current.health?.status !== "healthy" && !slowed)) {
                s.issues++;
                continue;
            }
            if (warming) {
                s.warming++;
                if (slowed) s.slowed++;
            } else {
                s.healthy++;
            }
        }
        return s;
    }, [emailsData.emails, statusById, warmupFor]);

    const statusPending = statusChecking ? "Checking…" : statusUnavailable ? "Unavailable" : undefined;
    const warmupToday = useMemo<WarmupToday>(() => {
        const out: WarmupToday = { state: statusChecking ? "checking" : statusUnavailable ? "unavailable" : "ready", sent: 0, target: 0, mailboxes: 0, inCampaign: 0 };
        for (const e of emailsData.emails ?? []) {
            if (statusById.get(e.id)?.in_campaign) out.inCampaign++;
            const w = warmupFor(e);
            if (w.activity !== "active") continue;
            out.mailboxes++;
            out.sent += w.sentToday ?? 0;
            out.target += w.info?.target_volume ?? e.warmup_base;
        }
        return out;
    }, [emailsData.emails, statusById, warmupFor, statusChecking, statusUnavailable]);

    // Mailboxes actively warming (enabled and not paused). Warmup pairs mailboxes
    // with each other, so too few starves it; the notice below warns on that.
    const warmupActive = useMemo(
        () => (emailsData.emails ?? []).filter(diagnosticWarmupActive).length,
        [emailsData.emails],
    );

    // Select all stands for every mailbox, so it waits until no page is missing.
    const listWhole = !emailsData.isLoadingRest && !emailsData.isIncomplete;
    const selectAllHeld = emailsData.isIncomplete
        ? "Select all needs every mailbox, and some couldn't be loaded"
        : "Select all waits until every mailbox is loaded";
    function isSelectedAll(): boolean {
        if (!listWhole) return false;
        return emailsData.emails
            ? emailsData.emails.length > 0 && selected.length === emailsData.emails.length
            : false;
    }

    // Every mailbox page is loaded, so the headers sort in the browser.
    const [sort, setSort] = useBrowseState<MailboxSort | null>("emails.sort", null, mailboxSort);
    const sortBy = (col: MailboxColumn) =>
        setSort((cur) =>
            cur?.by === col.id ? { by: col.id, reverse: !cur.reverse } : { by: col.id, reverse: !!col.sortAsc },
        );
    const sortedEmails = useMemo(() => {
        const list = emailsData.emails ?? [];
        const col = sort && MAILBOX_COLUMNS.find((c) => c.id === sort.by);
        if (!sort || !col?.sortValue) return groupMailboxes(list, p.user.tags);
        const value = col.sortValue;
        const dir = sort.reverse ? 1 : -1;
        return [...list].sort((a, b) => {
            const x = value(a, statusById.get(a.id), today, warmupFor(a));
            const y = value(b, statusById.get(b.id), today, warmupFor(b));
            if (x === y) return 0;
            return (x > y ? 1 : -1) * dir;
        });
    }, [emailsData.emails, sort, statusById, p.user.tags, today, warmupFor]);

    const rowActions = useMailboxRowActions();
    const selectedSet = useMemo(() => new Set(selected), [selected]);
    const toggleSelected = useCallback(
        (id: string) => setSelected((bef) => (bef.includes(id) ? bef.filter((i) => i !== id) : [...bef, id])),
        [],
    );

    // The list scrolls inside PageBody; the virtualized body below reads it.
    const [scrollEl, setScrollEl] = React.useState<HTMLElement | null>(null);
    const tableWrapRef = React.useCallback((node: HTMLDivElement | null) => setScrollEl(node?.parentElement ?? null), []);
    const tags = p?.user.tags ?? NO_TAGS;
    const statusErrored = statuses.isError;
    const renderRow = useCallback(
        (box: Inbox, index: number, measure: (node: HTMLTableRowElement | null) => void) => {
            const cloudRow = cloudConnected ? cloudRowFor(box.id) : undefined;
            const rowCloudUnavailable = cloudUnavailable || !!(cloudRow?.enrolled && !cloudRow.cloud?.health);
            const reported = statusById.get(box.id);
            const status = rowCloudUnavailable && reported?.health?.status === "healthy" && !reported.errors?.length ? undefined : reported;
            const cloudStatusPending = cloudInitial || rowCloudUnavailable;
            // Only a row with no status, or one still waiting on Cloud, shows pending; the rest skip the refetch's render.
            const statusPending = statusChecking && !inventoryUnavailable && !rowCloudUnavailable && !statusErrored && (!status || cloudStatusPending);
            return (
                <MailboxRow
                    warmup={warmupFor(box)}
                    key={box.id}
                    index={index}
                    measure={measure}
                    actions={rowActions}
                    box={box}
                    tags={tags}
                    status={status}
                    statusCurrent={!cloudInitial && !rowCloudUnavailable && currentStatusIds.has(box.id)}
                    lastReportedIssue={lastReportedIssues.get(box.id)}
                    statusPending={statusPending}
                    cloudStatusPending={cloudStatusPending}
                    cloudRemovalPending={cloudRemovalPending}
                    findings={advisor.get(box.id)}
                    canWarmup={canWarmup}
                    cloud={cloudRow}
                    cloudConnected={cloudConnected}
                    retiringDomain={retiringDomain.get(box.id)}
                    onRetiring={openMigration}
                    checked={selectedSet.has(box.id)}
                    onToggleSelect={toggleSelected}
                    onOpen={openDetail}
                />
            );
        },
        [cloudConnected, cloudRowFor, cloudUnavailable, statusById, cloudInitial, statusChecking, inventoryUnavailable, statusErrored, warmupFor, rowActions, tags, currentStatusIds, lastReportedIssues, cloudRemovalPending, advisor, canWarmup, retiringDomain, openMigration, selectedSet, toggleSelected, openDetail],
    );

    // Nothing connected yet. A workspace that only warms a linked self-hosted instance keeps the page and its status line,
    // and a member limited to some mailboxes is not the one to connect the first.
    const listedNone =
        !query && !tag && !restricted && !emailsData.isPending && !emailsData.isError && !emailsData.isIncomplete && !emailsData.isLoadingRest && emailsData.emails?.length === 0;
    const deciding = authConfigLoading || linkedInstances.isLoading;
    const starting = listedNone && (deciding || !linkedInstances.data?.data?.length);

    if (!canView) {
        return <NoAccess feature="email accounts" permissionLabel="Manage mailboxes" />;
    }

    if (starting) {
        return (
            <Page>
                <PageBody>
                    {!deciding && (
                        <StartScreen
                            selfHosted={cloud.selfHosted}
                            onConnect={(at) => {
                                setAddEmailIntent({ view: at });
                                p?.setAddEmail(true);
                            }}
                            onInvite={() => setInviteOpen(true)}
                        />
                    )}
                </PageBody>
                <ConnectLinksDialog open={inviteOpen} onClose={() => setInviteOpen(false)} />
            </Page>
        );
    }

    return (
        <Page>
            <PageTopbar
                eyebrow="Accounts"
                subtitle={
                    emailsData.isPending
                        ? "Loading…"
                        : emailsData.isError && emailsData.emails.length === 0
                          ? "Mailboxes unavailable"
                          : `${stats.total.toLocaleString()}${emailsData.isLoadingRest || emailsData.isIncomplete ? "+" : ""} mailbox${stats.total === 1 ? "" : "es"}`
                }
            >
                <MailboxImportsMenu />
                <TopbarAction variant="ghost" href="/app/emails/domains" icon={<GlobeIcon className="w-3 h-3" />}>
                    <span className="sr-only sm:not-sr-only">Sending domains</span>
                </TopbarAction>
                <MailboxesOrdersLink />
                <TopbarAction writes variant="ghost" onClick={() => setInviteOpen(true)} icon={<Link2Icon className="w-3 h-3" />}>
                    <span className="sr-only sm:not-sr-only">Invite client to connect</span>
                </TopbarAction>
                <AddAccountMenu onConnect={() => p?.setAddEmail(true)} />
            </PageTopbar>

            <AccountsTrendStrip warmup={warmupToday} filtered={!!query || !!tag} />

            <SectionBar
                label="Mailboxes"
                count={emailsData.emails?.length ?? 0}
                meta={
                    <>
                        <StatusCount label="Healthy" dot="bg-emerald-500" count={stats.healthy} pending={statusPending} />
                        <StatusCount label="Warming" dot="bg-sky-500" count={stats.warming} pending={statusPending} detail={stats.slowed > 0 ? `${stats.slowed} slowed` : undefined} />
                        <StatusCount label="Needs attention" dot="bg-amber-500" count={stats.issues} pending={statusPending} alert />
                    </>
                }
            >
                <SearchInput
                    value={query}
                    onChange={setQuery}
                    placeholder="Search by email…"
                    className="flex-1 sm:flex-none sm:w-56"
                />
                <PopoverMenu align="end">
                    <PopoverMenuTrigger asChild>
                        <SelectButton
                            icon={<FilterIcon className="w-3.5 h-3.5" />}
                            label={stag.title}
                        />
                    </PopoverMenuTrigger>
                    <PopoverMenuContent minWidth={200}>
                        <PopoverMenuLabel>Tags</PopoverMenuLabel>
                        <PopoverMenuItem
                            onSelect={() => setTag("")}
                            selected={!tag}
                        >
                            All accounts
                        </PopoverMenuItem>
                        {(p?.user.tags ?? []).map((t) => (
                            <PopoverMenuItem
                                key={t.id}
                                onSelect={() => setTag(tag === t.id ? "" : t.id)}
                                icon={<span className="size-2 rounded-full" style={{ backgroundColor: t.color }} />}
                                selected={tag === t.id}
                            >
                                {t.title}
                            </PopoverMenuItem>
                        ))}
                        <PopoverMenuSeparator />
                        <PopoverMenuItem
                            onSelect={() => p?.setTagsEdit(true)}
                            icon={<Settings2Icon className="w-3 h-3" />}
                        >
                            Manage tags
                        </PopoverMenuItem>
                    </PopoverMenuContent>
                </PopoverMenu>
            </SectionBar>

            <PageBody>
                {/* One stack with one gap, so the bar and the strips below it
                    sit evenly and the whole block collapses when all are empty. */}
                <div className="px-5 py-3 flex flex-col gap-2 empty:hidden">
                    <AdvisorSummaryBar surface="emails" noun="mailbox" nounPlural="mailboxes" />
                    <SigninMigrationBanner total={migration.data?.total ?? 0} groups={migration.data?.data} onOpen={() => openMigration()} />
                    <CloudPoolBanner />
                    {!emailsData.isLoading && <CloudPathsPanel mailboxCount={stats.total} />}
                    {/* Hosted, the pool is thousands of mailboxes: the pool-size advice is self-host only. */}
                    {cloud.selfHosted && (
                        <WarmupCoverageNotice
                            warmupCount={warmupActive}
                            totalCount={stats.total}
                            canWarmup={canWarmup}
                            onAdd={() => p?.setAddEmail(true)}
                            cloudConnected={cloud.connected}
                        />
                    )}
                </div>
                {emailsData.isLoading ? (
                    <div className="divide-y divide-slate-200/60">
                        {Array.from({ length: 6 }).map((_, i) => (
                            <div key={i} className="h-11 px-5 flex items-center gap-3">
                                <div className="w-3.5 h-3.5 bg-slate-100 rounded" />
                                <div className="w-6 h-6 rounded-full bg-slate-100 shrink-0" />
                                <div className="h-3 w-52 bg-slate-100 rounded animate-pulse" />
                                <div className="ml-auto h-3 w-16 bg-slate-100 rounded animate-pulse" />
                            </div>
                        ))}
                    </div>
                ) : emailsData.isError && emailsData.emails.length === 0 ? (
                    <EmptyBlock
                        title="Mailboxes unavailable"
                        body="The mailbox list could not be loaded, so no counts are shown."
                        cta={
                            <TopbarAction onClick={() => void emailsData.refetch()}>
                                Try again
                            </TopbarAction>
                        }
                    />
                ) : !emailsData.emails || emailsData.emails.length === 0 ? (
                    query || tag ? (
                    <EmptyBlock title="No mailbox matches" body="Try another search or tag." />
                    ) : (
                    <EmptyBlock
                        title="No email accounts yet"
                        body={emptyCopy.body}
                        cta={
                            <div className="flex flex-wrap items-center justify-center gap-2">
                                <BuyMailboxesButton size="sm" />
                                {emptyCopy.connectLabel && (
                                    <TopbarAction
                                        writes
                                        variant={storeOn ? "ghost" : "primary"}
                                        onClick={() => p?.setAddEmail(true)}
                                        icon={<PlusIcon className="w-3 h-3" />}
                                    >
                                        {emptyCopy.connectLabel}
                                    </TopbarAction>
                                )}
                            </div>
                        }
                    />
                    )
                ) : (
                    // table-fixed like the Leads list: every column but Mailbox
                    // carries a width, so one long address never widens the table.
                    // Columns key off the list's own width, not the viewport, since the sidebar takes a share of it.
                    <div ref={tableWrapRef} className="@container">
                        <table className="w-full table-fixed text-left">
                            <thead className="sticky top-0 bg-white z-[1]">
                                <tr className="border-b border-slate-200">
                                    <th className="pl-5 pr-2 py-2 w-11">
                                        <Checkbox
                                            checked={isSelectedAll()}
                                            disabled={!listWhole}
                                            title={listWhole ? undefined : selectAllHeld}
                                            onChange={() => {
                                                if (isSelectedAll()) {
                                                    const listed = new Set(emailsData.emails.map((em) => em.id));
                                                    setSelected((bef) => bef.filter((e) => !listed.has(e)));
                                                } else {
                                                    setSelected((bef) => {
                                                        const had = new Set(bef);
                                                        return [...bef, ...emailsData.emails.filter((em) => !had.has(em.id)).map((em) => em.id)];
                                                    });
                                                }
                                            }}
                                        />
                                    </th>
                                    {MAILBOX_COLUMNS.map((col) => (
                                        <MailboxTh key={col.id} col={col} sort={sort} onSort={sortBy} />
                                    ))}
                                    <th className="px-3 py-2 w-[84px] @2xl:w-[76px]"></th>
                                </tr>
                            </thead>
                            <MailboxTableBody rows={sortedEmails} scrollEl={scrollEl} renderRow={renderRow} />
                        </table>
                    </div>
                )}
                {emailsData.isLoadingRest && !emailsData.isPending && (
                    <div className="h-11 px-5 flex items-center gap-2 text-[12px] text-slate-400 border-b border-slate-200/60">
                        <Loader2Icon className="w-3.5 h-3.5 animate-spin" />
                        Loading more mailboxes…
                    </div>
                )}
                {emailsData.isIncomplete && (
                    <div className="h-11 px-5 flex items-center gap-2 text-[12px] text-amber-700 bg-amber-50/60 border-b border-amber-200/60">
                        <span>Showing {stats.total.toLocaleString()} mailboxes; the rest couldn't be loaded.</span>
                        <button
                            type="button"
                            onClick={() => void emailsData.fetchNextPage()}
                            className="ml-auto inline-flex items-center gap-1.5 h-7 px-2.5 rounded text-[12px] font-medium text-amber-800 hover:bg-amber-100 transition-colors"
                        >
                            <RotateCcwIcon className="w-3.5 h-3.5" />
                            Retry
                        </button>
                    </div>
                )}

                {selected.length > 0 && (
                    <div className="fixed bottom-[max(1.25rem,env(safe-area-inset-bottom))] left-1/2 -translate-x-1/2 z-30 flex flex-wrap justify-center max-w-[calc(100vw-1rem)] items-center gap-1.5 rounded-md border border-slate-200 bg-white shadow-[0_6px_20px_-4px_rgba(15,23,42,0.12),0_2px_4px_rgba(15,23,42,0.04)] px-2 py-1.5">
                        <div className="inline-flex items-center gap-1.5 px-2 h-7 rounded bg-sky-50 text-sky-700 text-[12px] font-medium">
                            <CheckIcon className="w-3 h-3" />
                            <span>{selected.length} selected</span>
                        </div>
                        {canWarmup && (
                            <button
                                type="button"
                                onClick={() => setBulkStart(selected)}
                                disabled={cloudRemovalPending || bulkStart !== null}
                                title={cloudRemovalPending ? "Waiting for Cloud mailbox ownership to be confirmed" : undefined}
                                className="disabled:opacity-50 inline-flex items-center gap-1.5 h-7 px-2.5 rounded text-[12px] font-medium text-orange-600 hover:bg-orange-50 transition-colors"
                            >
                                <PlayIcon className="w-3.5 h-3.5" />
                                Start warmup
                            </button>
                        )}
                        <button
                            type="button"
                            onClick={() => bulkWarmup("pause")}
                            className="inline-flex items-center gap-1.5 h-7 px-2.5 rounded text-[12px] font-medium text-slate-600 hover:bg-slate-100 transition-colors"
                        >
                            <PauseIcon className="w-3.5 h-3.5" />
                            Pause warmup
                        </button>
                        {selectedStatuses.off > 0 && (
                            <button
                                type="button"
                                onClick={() => bulkSwitch(true)}
                                disabled={switching}
                                className="disabled:opacity-50 inline-flex items-center gap-1.5 h-7 px-2.5 rounded text-[12px] font-medium text-sky-700 hover:bg-sky-50 transition-colors"
                            >
                                <PowerIcon className="w-3.5 h-3.5" />
                                Switch on
                            </button>
                        )}
                        {selectedStatuses.on > 0 && (
                            <button
                                type="button"
                                onClick={() => bulkSwitch(false)}
                                disabled={switching}
                                className="disabled:opacity-50 inline-flex items-center gap-1.5 h-7 px-2.5 rounded text-[12px] font-medium text-slate-600 hover:bg-slate-100 transition-colors"
                            >
                                <PowerOffIcon className="w-3.5 h-3.5" />
                                Switch off
                            </button>
                        )}
                        <BulkTagPopover ids={selected} />
                        <BulkPhotoButton ids={selected} />
                        <button
                            type="button"
                            onClick={() => setBulkSignature(true)}
                            className="inline-flex items-center gap-1.5 h-7 px-2.5 rounded text-[12px] font-medium text-slate-600 hover:bg-slate-100 transition-colors"
                        >
                            <PenLineIcon className="w-3.5 h-3.5" />
                            Signature
                        </button>
                        <div className="w-px h-4 bg-slate-200 mx-0.5" />
                        <button
                            type="button"
                            onClick={removeSelected}
                            disabled={removing || cloudRemovalPending}
                            className="inline-flex items-center gap-1.5 h-7 px-2.5 rounded text-[12px] font-medium text-red-600 hover:bg-red-50 disabled:opacity-50 transition-colors"
                        >
                            <Trash2Icon className="w-3.5 h-3.5" />
                            Remove
                        </button>
                        <button
                            type="button"
                            onClick={() => setSelected([])}
                            className="inline-flex items-center gap-1.5 h-7 px-2.5 rounded text-[12px] text-slate-500 hover:bg-slate-100 transition-colors"
                        >
                            <XIcon className="w-3.5 h-3.5" />
                            Clear
                        </button>
                    </div>
                )}
            </PageBody>

            <InboxDetails emails={emailsData.emails} view={view} setView={setView} initialTab={viewTab} tabIntentKey={tabIntentKey} onTabIntentConsumed={consumeTabIntent} canWarmup={canWarmup} />

            <ConnectLinksDialog open={inviteOpen} onClose={() => setInviteOpen(false)} />

            <SigninMigrationDialog
                open={migrationOpen}
                focusDomain={migrationFocus}
                onClose={() => setMigrationOpen(false)}
            />

            <BulkWarmupDialog
                open={bulkStart !== null}
                ids={bulkStart ?? []}
                ownershipPending={cloudRemovalPending}
                allowFollow={!(bulkStart ?? []).some((id) => cloud.isEnrolled(id))}
                onClose={() => setBulkStart(null)}
                onComplete={(ids) => {
                    const done = new Set(ids);
                    setSelected((current) => current.filter((id) => !done.has(id)));
                }}
            />

            <BulkSignatureDialog
                open={bulkSignature}
                mailboxes={selectedMailboxes}
                onClose={() => setBulkSignature(false)}
            />
        </Page>
    );
}

/* ── one mailbox row + its warmup dropdown ───────────────────────────── */

// revocationNote says what disconnecting does to the connection itself, which
// is not the same question for every provider. Google accepts a revocation and
// the app disappears from the customer's account; Microsoft publishes no
// endpoint for removing a single application, so all we can truthfully claim
// there is that our copy of the tokens is destroyed.
function revocationNote(provider?: string): string {
    if (provider === "gmail") return "Warmbly's access to the Google account is revoked.";
    if (provider === "outlook")
        return "The stored Microsoft tokens are destroyed; remove Warmbly itself from your Microsoft account privacy settings.";
    return "The stored credentials are destroyed.";
}

// bulkRevocationNote is the same answer for a mixed selection, which must not
// round up to the stronger claim.
function bulkRevocationNote(providers: Set<string>): string {
    if (providers.size === 0) return "";
    const gmail = providers.has("gmail");
    const outlook = providers.has("outlook");
    if (providers.size === 1 && (gmail || outlook)) return revocationNote(gmail ? "gmail" : "outlook");
    if (gmail && outlook)
        return "Google access is revoked; the Microsoft tokens are destroyed here, and Warmbly is removed from a Microsoft account by you.";
    if (outlook)
        return "The stored credentials are destroyed; remove Warmbly itself from your Microsoft account privacy settings.";
    if (gmail) return "The stored credentials are destroyed, and Google access is revoked.";
    // No OAuth mailbox in the selection, so there is no grant to mention.
    return "The stored credentials are destroyed.";
}

// removeErrorMessage pulls the API's own explanation out of a failed request.
function removeErrorMessage(err: unknown): string | undefined {
    const e = err as { response?: { data?: { message?: string } } };
    return e?.response?.data?.message;
}

const MailboxRow = React.memo(function MailboxRow({
    warmup,
    index,
    measure,
    actions,
    box,
    tags,
    status,
    statusCurrent,
    lastReportedIssue,
    statusPending,
    cloudStatusPending,
    cloudRemovalPending,
    findings,
    canWarmup,
    cloud,
    cloudConnected,
    retiringDomain,
    onRetiring,
    checked,
    onToggleSelect,
    onOpen,
}: {
    warmup: MailboxWarmup;
    /** Position in the virtualized list, read back when the row is measured. */
    index: number;
    measure: (node: HTMLTableRowElement | null) => void;
    actions: MailboxRowActions;
    box: Inbox;
    tags: Tag[];
    status?: AccountStatus;
    statusCurrent: boolean;
    lastReportedIssue?: { status: AccountStatus; observedAt: number };
    statusPending: boolean;
    cloudStatusPending: boolean;
    cloudRemovalPending: boolean;
    findings: AdvisorFinding[];
    canWarmup: boolean;
    cloud?: CloudLinkMailboxRow;
    cloudConnected: boolean;
    /** The domain moving off the retiring per-mailbox Google sign-in, when this mailbox is on it. */
    retiringDomain?: string;
    onRetiring: (domain: string) => void;
    checked: boolean;
    onToggleSelect: (id: string) => void;
    onOpen: (id: string, tab?: string) => void;
}) {
    const { confirm, workspaceZone } = actions;
    const warmupPending = actions.warmupPending.has(box.id);
    // Switched off by its owner or the platform; a revoked one needs a reconnect instead.
    const switchedOff = box.status === "inactive";
    // A purchase that ended has no mailbox left to switch back on.
    const canSwitchOn = switchedOff && purchaseState(box).kind !== "cancelled";

    // Disconnecting is unrecoverable and takes the mailbox's stored mail with
    // it, so the prompt says that rather than "are you sure". What happens to
    // the connection differs by provider and the copy has to differ with it:
    // Google accepts a revocation, Microsoft publishes no way for us to remove
    // one app, so promising it for Outlook would be a promise we cannot keep.
    const purchase = purchaseState(box);
    const askDisconnect = () => {
        if (cloudRemovalPending) return;
        confirm.show(
            cloud?.managed
                ? `Disconnect ${box.email} from this instance and stop its Cloud warmup sending and receiving? Imported mail and history on this instance are deleted. Its mailbox, sign-in and history stay in your Warmbly Cloud workspace.`
                : purchase.kind === "cancelled"
                  ? `Disconnect ${box.email}? Its subscription ended and the mailbox was already deleted; this deletes its imported mail and warmup history here. It cannot be undone.`
                  : `Disconnect ${box.email}? This deletes its imported mail, warmup history and credentials. ${revocationNote(box.provider)} It cannot be undone. Switch the mailbox off instead to just stop sending.`,
            async () => {
                try {
                    await actions.remove(box.id);
                    toast.success(`${box.email} disconnected`);
                } catch (e) {
                    toast.error(removeErrorMessage(e) ?? "The mailbox couldn't be disconnected");
                }
            },
        );
    };

    // Resolve the row's tag ids against the user's tag registry; cap the chips
    // so long tag lists don't crowd the email out of the cell.
    const rowTags = useMemo(
        () =>
            (box.tags ?? [])
                .map((id) => tags.find((t) => t.id === id))
                .filter((t): t is Tag => !!t),
        [box.tags, tags],
    );
    const shownTags = rowTags.slice(0, 3);
    const source = mailboxSource(box);
    const brand = mailboxBrand(box);

    const off = !box.warmup || box.test_mode === "off";
    const paused = !off && !!box.warmup && (!!box.warmup_paused_at || !diagnosticSendingAllowed(box));
    const active = diagnosticWarmupActive(box);
    const warming = warmup.activity === "active";

    const historicalIssue = !statusCurrent && lastReportedIssue && Date.now() - lastReportedIssue.observedAt <= LAST_REPORTED_ISSUE_MS ? lastReportedIssue : undefined;
    const stale = !!status && !statusCurrent;
    const displayedHealth = historicalIssue?.status ?? status;
    const tone = healthTone(displayedHealth);
    const ws = warmup.info;
    const dailyUsage = dailyUsageOn(status, utcToday());
    const inCampaign = status?.in_campaign;

    const inCloud = !!cloud?.enrolled;
    // Local actions wait until Cloud ownership is known; a missing report is not a local mailbox.
    const localOwned = !inCloud && warmup.source === "local";
    const cloudActivity = warmup.cloudActivity ?? warmup.activity;
    const cloudPaused = cloudActivity === "paused" || cloudActivity === "receive_only" || cloudActivity === "needs_credential";
    const cloudResume = cloudPaused || cloudActivity === "off";
    const cloudUnknown = cloudReportMissing(warmup);
    const cloudLabel = `Warmbly Cloud: ${warmupActivityLabel[warmup.activity]}`;
    const cloudSupported = providerSupported(box.provider);
    const cloudRun = async (fn: () => Promise<unknown>, ok: string) => {
        try {
            await fn();
            toast.success(ok);
        } catch (e) {
            if (!cloudMailboxPickerOpened(e)) toast.error(buildError(e as AppError));
        }
    };

    // A refused send outranks the count: it is why the count is not moving.
    const reportedFailure = inCloud ? cloudSendFailure(cloud?.cloud) : warming ? ws?.send_failure : undefined;
    // Provider pacing is absorbed by the scheduler; the drawer explains it.
    const sendFailure = reportedFailure?.kind === "provider_throttle" ? undefined : reportedFailure;
    const nextWarmup = warming && ws?.next_send_at ? nextSlotLabel(ws.next_send_at, undefined, box.timezone || workspaceZone || "UTC") : undefined;

    // Warmup column: what's flowing today and why.
    const warmupLabel = inCloud
        ? "Cloud"
        : warming
        ? `${ws?.current_volume ?? 0}/${ws?.target_volume ?? box.warmup_base}`
        : active
            ? "Stopped"
        : paused
            ? "Paused"
            : inCampaign && diagnosticSendingAllowed(box)
                ? "Health-check"
                : "Off";
    const warmupTone = sendFailure
        ? "text-rose-600"
        : inCloud
        ? cloudPaused
            ? "text-amber-600"
            : warming
              ? "text-orange-600"
              : "text-slate-400"
        : warming
        ? "text-orange-600"
        : active
            ? "text-slate-400"
        : paused
            ? "text-amber-600"
            : inCampaign && diagnosticSendingAllowed(box)
                ? "text-sky-600"
                : "text-slate-400";

    const run = (action: "start" | "pause" | "resume", verb: string) => {
        const execute = async () => {
            try {
                await actions.warmup(box.id, action);
                toast.success(`Warmup ${verb} for ${box.email}`);
            } catch (e) {
                toast.error(warmupErrorMessage(e as AppError));
            }
        };
        if (action === "start" || action === "resume") {
            confirm.show(START_WARMUP_NOTICE, execute);
        } else void execute();
    };

    const stopReset = () => {
        confirm.show(
            `Stop all diagnostic sending and receiving for ${box.email}? Ramp history and safety holds are retained. Updated workers recheck pending work, but accepted provider sends cannot be recalled.`,
            async () => {
                try {
                    await actions.warmup(box.id, "stop");
                    toast.success(`Warmup stopped for ${box.email}`);
                } catch (e) {
                    toast.error(warmupErrorMessage(e as AppError));
                }
            },
        );
    };

    const upsell = () => toast("Warmup is available on paid plans", { icon: "✨" });

    const warmupCell = cloudStatusPending ? (
        <span>{statusPending ? "Checking…" : "Unavailable"}</span>
    ) : warmupUnknown(warmup) ? (
            <span title={warmupActivityLabel[warmup.activity]}>{warmup.activity === "checking" ? "Checking…" : "Unavailable"}</span>
        ) : inCloud && cloud?.cloud ? (
            <span
                className="inline-flex items-center gap-1.5"
                title={
                    sendFailure
                        ? `Warmbly Cloud could not send from this mailbox: ${sendFailure.message}`
                        : `${cloudLabel}. ${cloud.cloud.sent_today} of ${cloud.cloud.warmup?.target_volume ?? cloud.cloud.settings.base} warmup emails sent today, reported by Warmbly Cloud`
                }
            >
                {sendFailure ? (
                    <AlertTriangleIcon className="w-3 h-3 shrink-0" />
                ) : cloudPaused ? (
                    <PauseIcon className="w-3 h-3 shrink-0" />
                ) : !warming ? (
                    <CircleSlashIcon className="w-3 h-3 shrink-0" />
                ) : (
                    <span className="campaign-grid shrink-0" aria-hidden />
                )}
                <span>
                    <AnimatedNumber value={cloud.cloud.sent_today} />
                    <span className="opacity-60">/{cloud.cloud.warmup?.target_volume ?? cloud.cloud.settings.base}</span>
                </span>
            </span>
        ) : inCloud ? (
            <span className="inline-flex items-center gap-1.5" title="Waiting for Warmbly Cloud to report">
                <CloudIcon className="w-3 h-3 shrink-0" />
                <span>{warmupLabel}</span>
            </span>
        ) : warming ? (
            <span
                className="inline-flex flex-col"
                title={
                    sendFailure
                        ? `The last warmup email was not sent: ${sendFailure.message}`
                        : `${ws?.current_volume ?? 0} of ${ws?.target_volume ?? box.warmup_base} warmup emails sent today${nextWarmup ? `. Next one is queued for ${nextWarmup}` : ""}`
                }
            >
                <span className="inline-flex items-center gap-1.5">
                    {sendFailure ? <AlertTriangleIcon className="w-3 h-3 shrink-0" /> : <span className="campaign-grid shrink-0" aria-hidden />}
                    <span>
                        <AnimatedNumber value={ws?.current_volume ?? 0} />
                        <span className="opacity-60">/{ws?.target_volume ?? box.warmup_base}</span>
                    </span>
                </span>
                {nextWarmup && !sendFailure && (
                    <span className="font-sans text-[10.5px] text-slate-400 truncate">next {nextWarmup}</span>
                )}
                <span className="font-sans text-[10.5px] text-slate-400 truncate">{warmupDaysLabel(box.warmup_days ?? 0)}</span>
            </span>
        ) : (
            <span
                className="inline-flex items-center gap-1.5 font-sans text-[11.5px] font-medium"
                title={
                    active
                        ? box.status === "revoked"
                            ? "Warmup is on, but the mailbox's access was revoked, so nothing is sent. Reconnect it to resume."
                            : "Warmup is on, but the mailbox is not, so nothing is sent. Switch the mailbox back on to resume."
                        : undefined
                }
            >
                {active ? (
                    <PowerOffIcon className="w-3 h-3 shrink-0" />
                ) : paused ? (
                    <PauseIcon className="w-3 h-3 shrink-0" />
                ) : inCampaign ? (
                    <ActivityIcon className="w-3 h-3 shrink-0" />
                ) : (
                    <RiFireLine className="w-3 h-3 shrink-0" />
                )}
                {warmupLabel}
            </span>
        );

    return (
        <tr
            ref={measure}
            data-index={index}
            onClick={() => onOpen(box.id)}
            className={`border-b border-slate-200/60 transition-colors group h-11 cursor-pointer ${checked ? "bg-sky-50/60" : "hover:bg-slate-50/80"}`}
        >
            <td className="pl-5 pr-2" onClick={(e) => e.stopPropagation()}>
                <Checkbox checked={checked} onChange={() => onToggleSelect(box.id)} />
            </td>
            <td className="px-3 py-2 @2xl:py-0 overflow-hidden">
                {/* The flag is a sibling of the open-row button, not a child:
                    it has its own trigger and nesting buttons is invalid. */}
                <div className="flex w-full min-w-0 items-center gap-2">
                <button type="button" onClick={(e) => { e.stopPropagation(); onOpen(box.id); }} className="flex min-w-0 flex-1 items-center gap-2.5 text-left">
                    <span className="relative shrink-0">
                        <ProviderLogo id={brand} size="md" title={source.title || source.label} className="rounded-full" />
                        {inCloud && (
                            <span
                                aria-hidden
                                className={`absolute -bottom-1 -right-1 size-3.5 rounded-full ring-2 ring-white inline-flex items-center justify-center text-white ${cloudPaused ? "bg-amber-500" : "bg-sky-600"}`}
                            >
                                <CloudIcon className="w-2 h-2" strokeWidth={3} />
                            </span>
                        )}
                    </span>
                    <div className="flex-1 min-w-0">
                        <div className="flex items-center gap-1.5 min-w-0 leading-tight">
                            <span className="text-[12.5px] font-medium text-slate-900 truncate">{box.email}</span>
                            {inCloud && (
                                <span
                                    title={cloudLabel}
                                    className={`hidden @2xl:inline-flex items-center gap-1 h-4 px-1.5 rounded-full text-[9.5px] font-medium uppercase tracking-[0.08em] shrink-0 ${cloudPaused ? "bg-amber-50 text-amber-600" : "bg-sky-600 text-white"}`}
                                >
                                    <CloudIcon className="w-2.5 h-2.5" /> Cloud
                                </span>
                            )}
                            {shownTags.map((t) => (
                                <span
                                    key={t.id}
                                    className="hidden @4xl:inline-flex items-center gap-1 h-4 px-1.5 rounded-full text-[9.5px] font-medium shrink-0"
                                    style={{ backgroundColor: `${t.color}1a`, color: labelInk(t.color) }}
                                >
                                    <span className="size-1.5 rounded-full" style={{ backgroundColor: t.color }} />
                                    {t.title}
                                </span>
                            ))}
                            {rowTags.length > shownTags.length && (
                                <span className="hidden @4xl:inline-flex items-center h-4 px-1 rounded-full bg-slate-100 text-slate-500 text-[9.5px] font-medium shrink-0">
                                    +{rowTags.length - shownTags.length}
                                </span>
                            )}
                        </div>
                        {/* Who it sends as, and how it connects: the vendor or grant chip, else the host. */}
                        <div className="mt-0.5 flex items-center gap-1.5 min-w-0 overflow-hidden text-[11px] text-slate-400 leading-tight">
                            {box.name && <span className="truncate shrink-0 max-w-[60%] text-slate-500">{box.name}</span>}
                            {box.name && <span className="text-slate-300">·</span>}
                            {source.kind !== "host" ? (
                                <MailboxSourceChip box={box} labelClassName="inline" />
                            ) : (
                                <span className="truncate" title={source.title}>{source.label}</span>
                            )}
                            <PartnerEnablementChip emailAccountId={box.id} />
                            {purchase.kind === "cancelled" && (
                                <span
                                    title={purchase.on ? `Subscription ended ${purchase.on}` : "Subscription ended"}
                                    className="inline-flex items-center gap-1 h-[18px] px-1.5 rounded-full border border-slate-200 bg-slate-50 text-slate-600 text-[10.5px] font-medium shrink-0"
                                >
                                    <CalendarXIcon className="w-2.5 h-2.5" />
                                    Cancelled{purchase.on ? ` ${purchase.on}` : ""}
                                </span>
                            )}
                            {inCloud && (
                                <span className={`inline-flex items-center gap-1 shrink-0 ${cloudPaused ? "text-amber-600" : "text-sky-600"}`}>
                                    <span className="text-slate-300">·</span>
                                    <CloudIcon className="w-2.5 h-2.5" />
                                    <span className="@4xl:hidden" title={cloudLabel}>Cloud</span>
                                    <span className="hidden @4xl:inline">{cloudLabel}</span>
                                </span>
                            )}
                            {inCampaign && (
                                <span className="hidden @4xl:inline-flex items-center gap-1 shrink-0 text-sky-600">
                                    <span className="text-slate-300">·</span>
                                    <ActivityIcon className="w-2.5 h-2.5" /> In campaign
                                </span>
                            )}
                        </div>
                        {/* Too narrow for the metric columns: the same readings, labelled, under the address. */}
                        <div className="@2xl:hidden mt-1.5 flex flex-wrap items-center gap-x-3 gap-y-1 min-w-0 leading-tight">
                            <MailboxStatusPill box={box} status={status} stale={stale} historicalIssue={historicalIssue} warmup={warmup} compact pending={statusPending} />
                            <span className="inline-flex items-center gap-1.5 whitespace-nowrap">
                                <span className="text-[10.5px] text-slate-400">Warmup</span>
                                <span className={`font-mono text-[11.5px] tabular-nums ${warmupTone}`}>{warmupCell}</span>
                            </span>
                            <span className="inline-flex items-center gap-1.5 whitespace-nowrap">
                                <span className="text-[10.5px] text-slate-400">Inbox</span>
                                <PlacementRateBadge rate={status?.warmup_placement} />
                            </span>
                            <span className="inline-flex items-center gap-1.5 whitespace-nowrap" title={status?.health ? tone.label : undefined}>
                                <span className="text-[10.5px] text-slate-400">Health</span>
                                <span className={`inline-flex items-center gap-1 font-mono text-[11.5px] font-medium tabular-nums ${tone.text}`}>
                                    <span className={`inline-flex w-1.5 h-1.5 rounded-full ${tone.dot}`} />
                                    {(historicalIssue || stale) && <span className="text-slate-500">Last observed</span>}
                                    {displayedHealth?.health?.score ?? "—"}
                                </span>
                            </span>
                        </div>
                    </div>
                </button>
                {retiringDomain !== undefined && <SigninRetiringChip onClick={() => onRetiring(retiringDomain)} />}
                <AdvisorRowFlag findings={findings} subject={box.email} />
                </div>
            </td>
            <td className={`px-3 overflow-hidden ${colShow("status")}`}>
                <MailboxStatusPill box={box} status={status} stale={stale} historicalIssue={historicalIssue} warmup={warmup} pending={statusPending} />
            </td>
            <td className={`px-3 overflow-hidden ${colShow("sent")}`}>
                {dailyUsage ? (
                    <span
                        className={`inline-flex items-center gap-1.5 font-mono text-[12px] tabular-nums ${dailyUsage.campaign_sent > 0 ? "text-sky-700" : "text-slate-500"}`}
                        title={`${dailyUsage.campaign_sent} of ${dailyUsage.campaign_limit || box.campaign_limit} campaign emails sent today`}
                    >
                        <SendIcon className="w-3 h-3 shrink-0 text-sky-500" />
                        <span>
                            <AnimatedNumber value={dailyUsage.campaign_sent} />
                            <span className="text-slate-400">/{dailyUsage.campaign_limit || box.campaign_limit}</span>
                        </span>
                    </span>
                ) : (
                    <Dash />
                )}
            </td>
            <td className={`px-3 overflow-hidden font-mono text-[12px] tabular-nums ${warmupTone} ${colShow("warmup")}`}>
                {warmupCell}
            </td>
            <td className={`px-3 ${colShow("inbox")}`}>
                <button
                    type="button"
                    onClick={(e) => { e.stopPropagation(); onOpen(box.id, "deliverability"); }}
                    aria-label="View warmup deliverability"
                    className="inline-flex items-center gap-1.5"
                >
                    <MailCheckIcon className="w-3 h-3 shrink-0 text-slate-400" />
                    <PlacementRateBadge rate={status?.warmup_placement} />
                </button>
            </td>
            <td className={`px-3 overflow-hidden ${colShow("health")}`}>
                <button
                    type="button"
                    onClick={(e) => { e.stopPropagation(); onOpen(box.id, "overview"); }}
                    className={`inline-flex items-center gap-1.5 text-[11px] font-medium max-w-full ${tone.text}`}
                    title={historicalIssue ? `Last observed ${new Date(historicalIssue.observedAt).toLocaleString()}. Current health unavailable.` : stale ? "Last known measurements. Current status is unconfirmed until a successful refresh." : status?.health?.issues?.join("\n") || "View mailbox health"}
                >
                    <span className={`inline-flex w-1.5 h-1.5 rounded-full shrink-0 ${tone.dot}`} />
                    <span className={`uppercase tracking-[0.08em] hidden @4xl:inline truncate ${tone.pulse && statusCurrent ? "text-shimmer" : ""}`}>{(historicalIssue || stale) && "Last observed: "}{tone.label}</span>
                </button>
            </td>
            <td className="px-3" onClick={(e) => e.stopPropagation()}>
                <div className="flex items-center gap-0.5 opacity-100 md:opacity-0 md:group-hover:opacity-100 transition-opacity">
                    <PopoverMenu align="end">
                        <PopoverMenuTrigger asChild>
                            <button
                                type="button"
                                aria-label="Warmup actions"
                                disabled={warmupPending}
                                className="size-7 @2xl:size-6 flex items-center justify-center rounded hover:bg-slate-100 text-slate-400 hover:text-orange-600 transition-colors cursor-pointer disabled:opacity-50"
                            >
                                {inCloud ? <CloudIcon className={`w-3.5 h-3.5 ${cloudPaused ? "text-amber-500" : "text-sky-600"}`} /> : <RiFireLine className={`w-3.5 h-3.5 ${warming ? "text-orange-500" : paused ? "text-amber-500" : ""}`} />}
                            </button>
                        </PopoverMenuTrigger>
                        <PopoverMenuContent minWidth={208}>
                            <PopoverMenuLabel>Warmup · {inCloud ? cloudLabel : box.status === "revoked" && !off ? "Needs reconnect" : switchedOff && !off ? "Mailbox off" : active ? "Active" : paused ? "Paused" : "Off"}</PopoverMenuLabel>
                            {canSwitchOn && (
                                <>
                                    <PopoverMenuItem onSelect={() => actions.switchOn(box.id, box.email)} icon={<PowerIcon className="w-3 h-3" />}>
                                        Switch the mailbox back on
                                    </PopoverMenuItem>
                                    <PopoverMenuSeparator />
                                </>
                            )}
                            {inCloud && (
                                <>
                                    <PopoverMenuItem
                                        disabled={cloudUnknown || cloudActivity === "inactive"}
                                        onSelect={() => void cloudRun(() => actions.cloudLifecycle(box.id, cloudResume ? "resume" : "pause"), cloudResume ? "Warmup resumed" : "Warmup paused")}
                                        icon={cloudResume ? <PlayIcon className="w-3 h-3" /> : <PauseIcon className="w-3 h-3" />}
                                    >
                                        {cloudActivity === "needs_credential" ? "Paused until Cloud holds its credential" : cloudUnknown ? "Cloud warmup status unavailable" : cloudResume ? "Resume in Warmbly Cloud" : "Pause in Warmbly Cloud"}
                                    </PopoverMenuItem>
                                    <PopoverMenuItem
                                        danger
                                        disabled={cloudRemovalPending || warmup.activity === "connecting" || warmup.activity === "removing"}
                                        onSelect={() =>
                                            confirm.show(
                                                cloud?.managed
                                                    ? `Remove ${box.email} from this instance and stop its Cloud warmup sending and receiving? Its mailbox, sign-in and history stay in your Warmbly Cloud workspace; campaigns here stop sending from it.`
                                                    : cloud?.independent_smtp || cloud?.cloud?.managed
                                                    ? `Disconnect Cloud warmup for ${box.email}? Its Cloud mailbox, credentials and warmup history stay on Cloud. Campaigns here keep their existing app-password connection. Cloud warmup sending and receiving stop until you restart them there.`
                                                    : cloud?.executor === "instance"
                                                    ? `Stop warming ${box.email} in the Warmbly pool? Its credential never left this server.`
                                                    : `Stop warming ${box.email} in the Warmbly pool? The cloud deletes its credential right away.`,
                                                async () => {
                                                    await cloudRun(() => actions.cloudUnenroll(box.id), cloud?.managed ? `${box.email} removed from this instance` : `${box.email} removed from the pool`);
                                                },
                                            )
                                        }
                                        icon={<CloudIcon className="w-3 h-3" />}
                                    >
                                        {cloud?.managed ? "Remove from this instance" : cloud?.independent_smtp || cloud?.cloud?.managed ? "Disconnect Cloud warmup" : "Remove from Warmbly Cloud"}
                                    </PopoverMenuItem>
                                    <PopoverMenuSeparator />
                                </>
                            )}
                            {localOwned && cloudConnected && cloudSupported && (
                                <PopoverMenuItem
                                    onSelect={() => void cloudRun(() => actions.cloudEnroll(box.id), `${box.email} is now warming in the pool`)}
                                    icon={<CloudIcon className="w-3 h-3" />}
                                >
                                    Warm in Warmbly Cloud
                                </PopoverMenuItem>
                            )}
                            {localOwned && off && (
                                <PopoverMenuItem onSelect={canWarmup ? () => run("start", "started") : upsell} icon={<PlayIcon className="w-3 h-3" />}>
                                    {canWarmup ? "Start warmup" : "Upgrade to start warmup"}
                                </PopoverMenuItem>
                            )}
                            {localOwned && paused && (
                                <PopoverMenuItem onSelect={canWarmup ? () => run("resume", "resumed") : upsell} icon={<PlayIcon className="w-3 h-3" />}>
                                    {canWarmup ? "Resume warmup" : "Upgrade to resume warmup"}
                                </PopoverMenuItem>
                            )}
                            {localOwned && active && (
                                <PopoverMenuItem onSelect={() => run("pause", "paused")} icon={<PauseIcon className="w-3 h-3" />}>
                                    Pause warmup
                                </PopoverMenuItem>
                            )}
                            {localOwned && (active || paused) && (
                                <PopoverMenuItem danger onSelect={stopReset} icon={<RotateCcwIcon className="w-3 h-3" />}>
                                    Stop &amp; reset
                                </PopoverMenuItem>
                            )}
                            <PopoverMenuSeparator />
                            <PopoverMenuItem onSelect={() => onOpen(box.id, "warmup")} icon={<RiFireLine className="w-3 h-3" />}>
                                Warmup settings
                            </PopoverMenuItem>
                            <PopoverMenuItem onSelect={() => onOpen(box.id, "deliverability")} icon={<MailCheckIcon className="w-3 h-3" />}>
                                Warmup deliverability
                            </PopoverMenuItem>
                            <PopoverMenuItem onSelect={() => onOpen(box.id, "overview")} icon={<GaugeIcon className="w-3 h-3" />}>
                                Mailbox health
                            </PopoverMenuItem>
                        </PopoverMenuContent>
                    </PopoverMenu>
                    <PopoverMenu align="end">
                        <PopoverMenuTrigger asChild>
                            <button
                                type="button"
                                className="size-7 @2xl:size-6 flex items-center justify-center rounded hover:bg-slate-100 text-slate-400 hover:text-slate-700 transition-colors cursor-pointer"
                                aria-label="Mailbox actions"
                            >
                                <RiMoreLine className="w-3.5 h-3.5" />
                            </button>
                        </PopoverMenuTrigger>
                        <PopoverMenuContent minWidth={208}>
                            {/* Health is a click on the row itself, which opens
                                the overview, so it is not repeated here. */}
                            <PopoverMenuItem onSelect={() => onOpen(box.id, "settings")} icon={<Settings2Icon className="w-3 h-3" />}>
                                Mailbox settings
                            </PopoverMenuItem>
                            {canSwitchOn && (
                                <PopoverMenuItem onSelect={() => actions.switchOn(box.id, box.email)} icon={<PowerIcon className="w-3 h-3" />}>
                                    Switch back on
                                </PopoverMenuItem>
                            )}
                            {box.status === "active" && (
                                <PopoverMenuItem onSelect={() => actions.switchOff(box.id, box.email)} icon={<PowerOffIcon className="w-3 h-3" />}>
                                    Switch off
                                </PopoverMenuItem>
                            )}
                            <PopoverMenuSeparator />
                            {/* The one obvious way to remove a single mailbox. It
                                used to exist only behind the row checkboxes and the
                                selection bar, which nobody finds when they want to
                                delete one thing. */}
                            {/* A purchase the workspace still pays for is cancelled in its settings, not disconnected. */}
                            {purchase.kind === "live" ? (
                                <PopoverMenuItem danger onSelect={() => onOpen(box.id, "settings")} icon={<CalendarXIcon className="w-3 h-3" />}>
                                    Cancel subscription…
                                </PopoverMenuItem>
                            ) : (
                                <PopoverMenuItem danger disabled={cloudRemovalPending} onSelect={askDisconnect} icon={<Trash2Icon className="w-3 h-3" />}>
                                    Disconnect mailbox
                                </PopoverMenuItem>
                            )}
                        </PopoverMenuContent>
                    </PopoverMenu>
                </div>
            </td>
        </tr>
    );
});

// Owns the virtualizer, so a scroll re-renders the rows near the viewport and not the page around them.
const MailboxTableBody = React.memo(function MailboxTableBody({
    rows,
    scrollEl,
    renderRow,
}: {
    rows: Inbox[];
    scrollEl: HTMLElement | null;
    renderRow: (box: Inbox, index: number, measure: (node: HTMLTableRowElement | null) => void) => React.ReactNode;
}) {
    const tbodyRef = React.useRef<HTMLTableSectionElement>(null);
    const [scrollMargin, setScrollMargin] = React.useState(0);
    React.useLayoutEffect(() => {
        if (!scrollEl) return;
        // Where the rows start inside the scroll box, which moves as the banners above them change.
        const measure = () => {
            const body = tbodyRef.current;
            if (!body) return;
            const m = Math.round(body.getBoundingClientRect().top - scrollEl.getBoundingClientRect().top + scrollEl.scrollTop);
            setScrollMargin((prev) => (prev === m ? prev : m));
        };
        measure();
        if (typeof ResizeObserver === "undefined") return;
        const ro = new ResizeObserver(measure);
        for (const child of Array.from(scrollEl.children)) ro.observe(child);
        return () => ro.disconnect();
    }, [scrollEl]);
    const rowVirtualizer = useVirtualizer({
        count: rows.length,
        getScrollElement: () => scrollEl,
        estimateSize: () => 44,
        getItemKey: (i) => rows[i]?.id ?? i,
        overscan: 12,
        scrollMargin,
        initialRect: { width: 0, height: 800 },
    });
    const virtualRows = rowVirtualizer.getVirtualItems();
    const padTop = virtualRows.length ? virtualRows[0].start - scrollMargin : 0;
    const padBottom = virtualRows.length
        ? Math.max(0, rowVirtualizer.getTotalSize() - (virtualRows[virtualRows.length - 1].end - scrollMargin))
        : 0;
    const columnCount = MAILBOX_COLUMNS.length + 2;
    return (
        <tbody ref={tbodyRef}>
            {padTop > 0 && (
                <tr aria-hidden style={{ height: padTop }}>
                    <td colSpan={columnCount} className="p-0" />
                </tr>
            )}
            {virtualRows.map((v) => {
                const box = rows[v.index];
                return box ? renderRow(box, v.index, rowVirtualizer.measureElement) : null;
            })}
            {padBottom > 0 && (
                <tr aria-hidden style={{ height: padBottom }}>
                    <td colSpan={columnCount} className="p-0" />
                </tr>
            )}
        </tbody>
    );
});

// Keyed by the mailbox object, so a row whose inputs did not change keeps its warmup and skips its render.
const warmupCache = new WeakMap<Inbox, { status?: AccountStatus; source: WarmupSource; warmup: MailboxWarmup }>();
function cachedWarmup(box: Inbox, status: AccountStatus | undefined, source: WarmupSource): MailboxWarmup {
    const hit = warmupCache.get(box);
    if (hit && hit.status === status && hit.source === source) return hit.warmup;
    const warmup = resolveMailboxWarmup(box, status, source);
    warmupCache.set(box, { status, source, warmup });
    return warmup;
}

// A refusal the server explains with a code (a seed inbox, a blocked pool)
// reads better as its own sentence than as a generic failure.
function warmupErrorMessage(e: AppError | null | undefined): string {
    if (e?.code === "mailbox_is_seed") {
        return e.message || "This mailbox is a placement seed inbox, and seeds never warm up. Remove it from your seed inboxes first.";
    }
    if (e?.code && e.message) return e.message;
    return "Couldn't update warmup";
}

/* ── columns ─────────────────────────────────────── */

type MailboxColumnId = "mailbox" | "status" | "sent" | "warmup" | "inbox" | "health";

interface MailboxColumn {
    id: MailboxColumnId;
    label: string;
    header?: React.ReactNode;
    // Width of the header cell, which sets the column in a fixed table.
    className: string;
    // Container breakpoint the column appears at, shared by the header and the row's cell.
    show?: string;
    align?: "right";
    // Whether the first click sorts ascending (text) rather than descending.
    sortAsc?: boolean;
    sortValue?: (box: Inbox, status: AccountStatus | undefined, today: string, warmup: MailboxWarmup) => string | number;
}

interface MailboxSort {
    by: MailboxColumnId;
    reverse: boolean;
}

const MAILBOX_COLUMNS: MailboxColumn[] = [
    { id: "mailbox", label: "Mailbox", className: "", sortAsc: true, sortValue: (b) => b.email.toLowerCase() },
    {
        id: "status",
        label: "Status",
        header: (
            <>
                <span className="sr-only">Status</span>
                <span aria-hidden className="hidden @4xl:inline">Status</span>
            </>
        ),
        className: "w-12 @4xl:w-32",
        show: "hidden @2xl:table-cell",
        // Problems first, then idle, warming, sending, sending and warming.
        sortValue: (b, s, _today, w) =>
            b.status !== "active" || s?.errors?.length
                ? -1
                : (s?.in_campaign ? 2 : 0) + (w.activity === "active" ? 1 : 0),
    },
    {
        id: "sent",
        label: "Sent today",
        header: <InfoHeader label="Sent today" title="Campaign emails sent from this mailbox today, against its daily cap." aria="How sends are counted" />,
        className: "w-32",
        show: "hidden @5xl:table-cell",
        sortValue: (_, s, today) => dailyUsageOn(s, today)?.campaign_sent ?? -1,
    },
    {
        id: "warmup",
        label: "Warmup",
        header: <InfoHeader label="Warmup" title="Warmup emails sent today, against today's ramp target." aria="How warmup is counted" />,
        className: "w-28",
        show: "hidden @2xl:table-cell",
        sortValue: (_b, _s, _today, w) => !warmupUnknown(w) && (w.source === "cloud" || w.activity === "active") ? (w.sentToday ?? -1) : -1,
    },
    {
        id: "inbox",
        label: "Inbox",
        header: (
            <InfoHeader
                label="Inbox"
                title="Share of warmup mail that reached the inbox at Google, Microsoft and Yahoo over the last 7 days. Smaller mail hosts run their own filters and are not counted."
                aria="How the inbox rate is measured"
            />
        ),
        className: "w-24",
        show: "hidden @2xl:table-cell",
        sortValue: (_, s) => s?.warmup_placement?.inbox_rate ?? -1,
    },
    {
        id: "health",
        label: "Health",
        header: (
            <>
                <span className="sr-only">Health</span>
                <span aria-hidden className="hidden @4xl:inline">
                    <InfoHeader label="Health" title="The mailbox's overall health score out of 100: connection, errors, bounces and warmup standing. Click it for the details." aria="How health is scored" />
                </span>
            </>
        ),
        className: "w-10 @4xl:w-32",
        show: "hidden @2xl:table-cell",
        sortValue: (_, s) => s?.health?.score ?? -1,
    },
];

function colShow(id: MailboxColumnId): string {
    return MAILBOX_COLUMNS.find((c) => c.id === id)?.show ?? "";
}

// A header cell; a sortable one is the sort control, like the Leads list.
function MailboxTh({ col, sort, onSort }: { col: MailboxColumn; sort: MailboxSort | null; onSort: (col: MailboxColumn) => void }) {
    const base = `px-3 py-2 text-[10px] font-medium text-slate-400 uppercase tracking-[0.14em] truncate ${col.className} ${col.show ?? ""} ${col.align === "right" ? "text-right" : ""}`;
    const content = col.header ?? col.label;
    if (!col.sortValue) return <th className={base}>{content}</th>;
    const active = sort?.by === col.id;
    const Dir = sort?.reverse ? ArrowUpIcon : ArrowDownIcon;
    return (
        <th className={base} aria-sort={active ? (sort?.reverse ? "ascending" : "descending") : "none"}>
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

// What the mailbox is doing right now. Cold sending and warmup run side by
// side, so both show when both are on; a problem that stops it wins.
// compact spells a problem out, since it is the one reading a phone must not miss.
function MailboxStatusPill({ box, status, stale, historicalIssue, warmup, compact = false, pending = false }: { box: Inbox; status?: AccountStatus; stale: boolean; historicalIssue?: { status: AccountStatus; observedAt: number }; warmup: MailboxWarmup; compact?: boolean; pending?: boolean }) {
    const warming = warmup.activity === "active";
    if (historicalIssue && box.status === "active") return <span className="text-[10.5px] text-amber-700" title={`Last observed ${new Date(historicalIssue.observedAt).toLocaleString()}. Current status unavailable.`}>Last reported issue</span>;
    const critical = status?.errors?.find((e) => e.severity?.toUpperCase() === "CRITICAL");
    const error = critical ?? status?.errors?.[0];
    const stopped = !!critical || status?.health?.status === "error";
    const lifecycle = status?.send_lifecycle;
    const { resting, sending } = mailboxColdActivity(status);

    let problem: { label: string; text: string; Icon: LucideIcon; title: string } | null = null;
    if (box.status === "revoked") problem = { label: "Reconnect", text: "text-rose-600", Icon: UnplugIcon, title: "Access was revoked at the provider. Reconnect the mailbox to send and warm again." };
    else if (box.status !== "active") {
        // Warmbly switches off a mailbox whose server stayed unreachable or refused its sign-in; say so rather than imply a person did.
        const unreachable = status?.errors?.find((e) => e.error_code === "MAILBOX_UNREACHABLE" || e.error_code === "INVALID_CREDENTIALS");
        const why = unreachable ? `${unreachable.message} ${unreachable.action_required ?? ""}`.trim() : "Switched off on this instance: campaign sending, local warmup and sync are stopped.";
        problem = { label: "Off", text: "text-slate-500", Icon: CircleSlashIcon, title: `${why} ${warmup.source === "cloud" ? `Warmbly Cloud: ${warmupActivityLabel[warmup.activity]}.` : unreachable ? "" : "Switch it back on from the row's menu or its Settings tab."}`.trim() };
    }
    else if (status?.send_pause) problem = { label: "Paused", text: "text-amber-600", Icon: PauseCircleIcon, title: sendPauseSummary(status.send_pause) };
    else if (error) {
        const title = error.action_required ? `${error.title}. ${error.action_required}` : error.title;
        // Only a critical report stops the mailbox; a warning (a dropped connection, a busy server) is retried on its own.
        problem = stopped
            ? { label: "Error", text: "text-rose-600", Icon: AlertTriangleIcon, title }
            : { label: "Retrying", text: "text-amber-600", Icon: RotateCcwIcon, title };
    }
    if (problem) {
        const { Icon } = problem;
        const cachedError = stale && box.status === "active";
        const label = cachedError ? `Last observed: ${problem.label}` : problem.label;
        return (
            <span className={`inline-flex items-center gap-1.5 max-w-full text-[10.5px] font-medium uppercase tracking-[0.08em] ${problem.text}`} title={cachedError ? `Last observed: ${problem.title}. Current status unconfirmed.` : problem.title}>
                <Icon className="w-3 h-3 shrink-0" />
                <span className="sr-only">{label}</span>
                <span aria-hidden className={`${compact ? "inline" : "hidden @4xl:inline"} truncate`}>{label}</span>
            </span>
        );
    }

    if (!status) return <span className="text-[10.5px] text-slate-500">{pending ? "Checking…" : "Unavailable"}</span>;

    // One word; the icons beside it say which activities are on. An unknown warmup state is not reported as idle.
    const idle = !warmupUnknown(warmup) ? "Idle" : warmup.activity === "checking" ? "Checking…" : warmup.activity === "unavailable" ? "Unavailable" : "Pending";
    const label = sending && warming ? "Active" : sending ? "Sending" : resting ? (lifecycle?.state === "reserve" ? "Reserve" : "Resting") : warming ? "Warming" : idle;
    const title = [
        sending ? "Sending campaign emails" : resting ? `Held out of campaign sending${lifecycle?.reason ? `: ${lifecycle.reason}` : ""}` : "Not in a live campaign",
        `${warmup.source === "cloud" ? "Warmbly Cloud: " : ""}${warmupActivityLabel[warmup.activity]}`,
    ].join(", ");
    const text = sending ? "text-sky-700" : resting ? "text-violet-600" : warming ? "text-orange-600" : "text-slate-400";
    return (
        <span className={`inline-flex items-center gap-1.5 max-w-full text-[10.5px] font-medium uppercase tracking-[0.08em] ${text}`} title={stale ? `Last observed: ${title}. Current status unconfirmed.` : title}>
            <span className="inline-flex items-center gap-0.5 shrink-0">
                {sending && <SendIcon className="w-3 h-3 text-sky-600" />}
                {resting && <MoonIcon className="w-3 h-3 text-violet-500" />}
                {warming && <FlameIcon className="w-3 h-3 text-orange-500" />}
                {!sending && !resting && !warming && <CircleSlashIcon className="w-3 h-3" />}
            </span>
            <span className="sr-only">{stale && "Last observed: "}{label}</span>
            <span aria-hidden className={`hidden @4xl:inline truncate ${!stale && (sending || warming) ? "text-shimmer" : ""}`}>{stale && "Last observed: "}{label}</span>
        </span>
    );
}
