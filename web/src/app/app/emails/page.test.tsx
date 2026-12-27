import { act, cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { QueryClient, QueryClientProvider, useQuery } from "@tanstack/react-query";
import { createMemoryHistory, createRootRoute, createRouter, RouterProvider } from "@tanstack/react-router";
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import type Inbox from "@/lib/api/models/app/emails/Inbox";
import type Tag from "@/lib/api/models/app/Tag";
import type * as UserModule from "@/hooks/context/user";
import type AccountStatus from "@/lib/api/models/app/analytics/AccountStatus";
import type * as BulkMailboxesModule from "@/lib/api/client/app/emails/bulkMailboxes";
import type { CloudLinkMailboxRow } from "@/lib/api/models/app/cloudlink/CloudLink";
import { utcToday } from "@/lib/campaignPeriod";
import AddressesPage from "./page";

const { tags, rows, statusState, confirm, cloudRows, warmupUpdate, warmupStart } = vi.hoisted(() => ({
    confirm: vi.fn(),
    warmupUpdate: vi.fn(),
    warmupStart: vi.fn(),
    cloudRows: new Map<string, CloudLinkMailboxRow>(),
    statusState: { data: [] as AccountStatus[], observations: [] as { status: AccountStatus; observedAt: number; current: boolean }[], isLoading: false, isFetching: false, isError: false, cloudConnected: false, cloudLoading: false, cloudRefreshing: false, cloudUnavailable: false, emailsLoading: false, emailsError: false, emailsIncomplete: false },
    tags: [
        { id: "sending", title: "Sending account", color: "#0088cc", position: 0 },
        { id: "serveblink", title: "Serveblink.com", color: "#008800", position: 1 },
        { id: "virevow", title: "Virevow.com", color: "#8800cc", position: 2 },
    ] as Tag[],
    rows: [
        { id: "sara", email: "sara@virevow.example", tags: ["virevow", "sending"] },
        { id: "kavya", email: "kavya@serveblink.example", tags: ["serveblink", "sending"] },
        { id: "ananya", email: "ananya@serveblink.example", tags: ["sending", "serveblink"] },
        { id: "julie", email: "julie@serveblink.example", tags: ["serveblink", "sending"] },
    ].map((row) => ({ ...row, name: row.id, status: "active", provider: "gmail", campaign_limit: 50 })) as Inbox[],
}));

vi.mock("@/hooks/context/user", async (original) => ({
    ...await original<typeof UserModule>(),
    useUserProfile: () => ({ user: { id: "tag-order-user", tags } }),
}));
const confirmContext = vi.hoisted(() => ({ value: undefined as unknown }));
vi.mock("@/hooks/context/confirm", () => ({ useConfirm: () => (confirmContext.value ??= { show: confirm }) }));
vi.mock("@/hooks/usePermission", () => ({ usePermission: () => true, useAccessRestricted: () => false }));
vi.mock("@/lib/api/hooks/app/emails/useEmails", () => ({
    default: ({ tag }: { tag: string }) => ({ emails: statusState.emailsLoading || statusState.emailsError ? [] : tag ? rows.filter((row) => row.tags.includes(tag)) : rows, isLoading: statusState.emailsLoading, isPending: statusState.emailsLoading, isError: statusState.emailsError || statusState.emailsIncomplete, isIncomplete: statusState.emailsIncomplete, refetch: vi.fn() }),
}));
vi.mock("@/lib/api/hooks/app/analytics/useAccountStatuses", () => ({ default: () => ({ ...statusState, observations: statusState.observations.length ? statusState.observations : statusState.data.map((status) => ({ status, observedAt: 0, current: !statusState.isFetching && !statusState.isError })) }) }));
vi.mock("@/lib/api/hooks/app/subscription/useFeatureStatus", () => ({ default: () => ({ data: { can_use_warmup: true } }) }));
vi.mock("@/lib/api/hooks/auth/useAuthConfig", () => ({ default: () => ({ data: {}, isLoading: false }) }));
vi.mock("@/lib/api/hooks/app/emails/useMailboxGrants", () => ({ useSigninMigration: () => ({ data: { data: [] } }) }));
// Stable like the real hooks, so memoized rows can skip a render.
const stableHooks = vi.hoisted(() => {
    const noFindings: never[] = [];
    return { advisor: { get: () => noFindings }, rowFor: (id: string) => cloudRows.get(id), isEnrolled: (id: string) => cloudRows.get(id)?.enrolled === true };
});
vi.mock("@/lib/api/hooks/app/advisor/useAdvisor", () => ({ useAdvisorEntityIndex: () => stableHooks.advisor }));
vi.mock("@/hooks/useCloudPool", () => ({ default: () => ({ selfHosted: false, connected: statusState.cloudConnected, loading: statusState.cloudLoading, refreshing: statusState.cloudRefreshing, unavailable: statusState.cloudUnavailable, observedAt: 0, rowFor: stableHooks.rowFor, isEnrolled: stableHooks.isEnrolled }) }));
vi.mock("@/lib/api/hooks/app/cloudlink/useCloudLink", () => ({
    useEnrollCloudLinkMailbox: () => ({}), useUnenrollCloudLinkMailbox: () => ({}), useCloudLinkMailboxLifecycle: () => ({}),
    usePoolLinkInstances: () => ({ isLoading: false }),
}));
vi.mock("@/lib/api/hooks/app/emails/useWarmupLifecycle", () => ({ default: () => ({}), warmupLifecycleOptions: () => ({}) }));
vi.mock("@/lib/api/hooks/app/emails/useRemoveEmail", () => ({ default: () => ({}), removeEmailOptions: () => ({}) }));
const bulkWarmup = vi.hoisted(() => vi.fn());
vi.mock("@/lib/api/client/app/emails/bulkMailboxes", async (original) => ({ ...await original<typeof BulkMailboxesModule>(), bulkWarmupEmails: bulkWarmup }));
vi.mock("@/components/app/emails/useMailboxSwitch", () => ({ default: () => ({}), switchOffPrompt: vi.fn() }));
vi.mock("@/components/app/emails/InboxDetails", () => ({ default: () => null }));
vi.mock("@/lib/api/client/app/emails/updateEmail", () => ({ default: warmupUpdate }));
vi.mock("@/lib/api/client/app/emails/warmupLifecycle", () => ({ default: warmupStart }));
vi.mock("@/components/app/emails/migration/SigninMigrationDialog", () => ({ default: () => null }));
vi.mock("@/components/app/emails/import/MailboxImportsMenu", () => ({ default: () => null }));
vi.mock("@/components/app/emails/CloudPathsPanel", () => ({ default: () => null }));
vi.mock("@/components/app/advisor/AdvisorRowFlag", () => ({ default: () => null }));
vi.mock("@/components/app/advisor/AdvisorSummaryBar", () => ({ default: () => null }));
// One logo per row, so its render count is the number of row renders.
const providerLogoRenders = vi.hoisted(() => ({ count: 0 }));
vi.mock("@/components/app/emails/ProviderLogo", () => ({ default: () => { providerLogoRenders.count++; return null; } }));

async function renderPage(tag = "", client = new QueryClient({ defaultOptions: { queries: { retry: false } } }), observe?: () => void) {
    function PageWithReports() {
        useQuery({ queryKey: ["cloud-link", "workspace", "mailboxes"], queryFn: async () => { observe?.(); return [...cloudRows.values()]; }, enabled: !!observe, staleTime: Infinity });
        return <AddressesPage />;
    }
    const router = createRouter({
        routeTree: createRootRoute({ component: PageWithReports }),
        history: createMemoryHistory({ initialEntries: [`/${tag ? `?tag=${tag}` : ""}`] }),
    });
    await router.load();
    return render(
        <QueryClientProvider client={client}>
            <RouterProvider router={router} />
        </QueryClientProvider>,
    );
}

function setCloudRows(list: CloudLinkMailboxRow[]) {
    cloudRows.clear();
    for (const row of list) cloudRows.set(row.id, row);
}

function orderedEmails() {
    return screen.getAllByRole("row").slice(1).map((row) => within(row).getByText(/@/).textContent);
}

function measuredStatus(row: Inbox): AccountStatus {
    return { id: row.id, email: row.email, provider: "gmail", status: "active", last_synced_at: null, health: { status: "healthy", score: 100 }, errors: [], daily_usage: { date: utcToday(), campaign_sent: 0, campaign_limit: 50 }, in_campaign: false };
}

// jsdom lays nothing out; the virtualized rows need a viewport to fill.
beforeAll(() => {
    Object.defineProperty(HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 800 });
});
afterAll(() => {
    delete (HTMLElement.prototype as { clientHeight?: number }).clientHeight;
});

beforeEach(() => {
    statusState.cloudConnected = false;
    cloudRows.clear();
});

describe("mailbox ordering with a tag filter", () => {
    beforeEach(() => {
        confirm.mockReset();
        warmupUpdate.mockReset().mockResolvedValue({});
        warmupStart.mockReset().mockResolvedValue({});
        sessionStorage.clear();
        statusState.data = [];
        statusState.observations = [];
        statusState.isLoading = false;
        statusState.isFetching = false;
        statusState.isError = false;
        statusState.cloudLoading = false;
        statusState.cloudRefreshing = false;
        statusState.cloudUnavailable = false;
        vi.spyOn(window, "scrollTo").mockImplementation(() => {});
    });
    afterEach(() => {
        cleanup();
        vi.restoreAllMocks();
    });

    it("keeps the existing All Accounts tag-set grouping and email order", async () => {
        await renderPage();
        expect(orderedEmails()).toEqual(["ananya@serveblink.example", "julie@serveblink.example", "kavya@serveblink.example", "sara@virevow.example"]);
    });

    it("re-renders only the row whose selection changed", async () => {
        statusState.data = rows.map(measuredStatus);
        await renderPage();
        const before = providerLogoRenders.count;
        fireEvent.click(within(screen.getByRole("row", { name: /julie@serveblink.example/ })).getByRole("checkbox"));
        expect(within(screen.getByRole("row", { name: /julie@serveblink.example/ })).getByRole("checkbox")).toBeChecked();
        expect(providerLogoRenders.count - before).toBe(1);
    });

    it.each(["cloudLoading", "cloudUnavailable"] as const)("defers disconnect, bulk removal and warmup start while ownership is %s", async (unknown) => {
        statusState[unknown] = true;
        await renderPage();
        const row = screen.getAllByRole("row")[1];
        fireEvent.click(within(row).getByRole("checkbox"));
        expect(screen.getByRole("button", { name: "Remove" })).toBeDisabled();
        expect(screen.getByRole("button", { name: "Start warmup" })).toBeDisabled();
        fireEvent.click(within(row).getByRole("button", { name: "Mailbox actions" }));
        const disconnect = screen.getByRole("menuitem", { name: "Disconnect mailbox" });
        expect(disconnect).toBeDisabled();
        fireEvent.click(disconnect);
        expect(confirm).not.toHaveBeenCalled();
        statusState[unknown] = false;
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(screen.getByRole("button", { name: "Start warmup" })).toBeEnabled();
    });

    it.each(["cloudLoading", "cloudRefreshing", "cloudUnavailable"] as const)("preserves bulk warmup settings and waits for ownership during %s", async (unknown) => {
        await renderPage();
        fireEvent.click(within(screen.getAllByRole("row")[1]).getByRole("checkbox"));
        fireEvent.click(screen.getByRole("button", { name: "Start warmup" }));
        const dialog = screen.getByRole("dialog", { name: "Start warmup" });
        fireEvent.click(within(dialog).getByRole("button", { name: "Weekdays" }));

        statusState[unknown] = true;
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(within(dialog).getByRole("status")).toHaveTextContent("Waiting for mailbox ownership to be confirmed.");
        expect(within(dialog).getByRole("button", { name: "Start warmup" })).toBeDisabled();
        fireEvent.click(within(dialog).getByRole("button", { name: "Start warmup" }));
        expect(warmupUpdate).not.toHaveBeenCalled();
        expect(warmupStart).not.toHaveBeenCalled();

        statusState[unknown] = false;
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(screen.getByRole("dialog", { name: "Start warmup" })).toBe(dialog);
        expect(within(dialog).getByRole("button", { name: "Weekdays" })).toHaveAttribute("aria-pressed", "true");
        expect(within(dialog).getByRole("button", { name: "Start warmup" })).toBeEnabled();
    });

    it("keeps an in-flight bulk start visible through a refresh and preserves other selections on completion", async () => {
        let finishStart = () => {};
        warmupStart.mockImplementation(() => new Promise<void>((resolve) => { finishStart = resolve; }));
        await renderPage();
        fireEvent.click(within(screen.getByRole("row", { name: /ananya@serveblink.example/ })).getByRole("checkbox"));
        fireEvent.click(screen.getByRole("button", { name: "Start warmup" }));
        const dialog = screen.getByRole("dialog", { name: "Start warmup" });
        fireEvent.click(within(dialog).getByRole("button", { name: "Start warmup" }));
        await waitFor(() => expect(warmupStart).toHaveBeenCalledWith("ananya", "start"));
        try {
            statusState.cloudRefreshing = true;
            fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
            expect(within(dialog).getByRole("button", { name: "Close" })).toBeDisabled();
            fireEvent.click(within(screen.getByRole("row", { name: /julie@serveblink.example/ })).getByRole("checkbox"));
            expect(dialog).toHaveTextContent("1 mailbox selected.");

            statusState.cloudRefreshing = false;
            fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
            expect(screen.getByRole("dialog", { name: "Start warmup" })).toBe(dialog);
            expect(within(dialog).getByRole("button", { name: "Start warmup" })).toBeDisabled();
            expect(warmupStart).toHaveBeenCalledTimes(1);
        } finally {
            await act(async () => { finishStart(); });
        }
        await waitFor(() => expect(screen.queryByRole("dialog", { name: "Start warmup" })).not.toBeInTheDocument());
        expect(screen.getByText("1 selected")).toBeInTheDocument();
        expect(within(screen.getByRole("row", { name: /julie@serveblink.example/ })).getByRole("checkbox")).toBeChecked();
    });

    it("keeps failed bulk starts selected so retry only sends requests for those mailboxes", async () => {
        warmupUpdate.mockImplementation(async (id: string) => {
            if (id === "julie") throw new Error("Settings unavailable");
        });
        warmupStart.mockImplementation(async (id: string) => {
            if (id === "kavya") throw new Error("Start unavailable");
        });
        await renderPage();
        const checkbox = (email: string) => within(screen.getByRole("row", { name: new RegExp(email.replaceAll(".", "\\.")) })).getByRole("checkbox");
        for (const row of rows.filter((row) => row.id !== "sara")) fireEvent.click(checkbox(row.email));
        fireEvent.click(screen.getByRole("button", { name: "Start warmup" }));
        fireEvent.click(within(screen.getByRole("dialog", { name: "Start warmup" })).getByRole("button", { name: "Start warmup" }));
        await waitFor(() => expect(screen.queryByRole("dialog", { name: "Start warmup" })).not.toBeInTheDocument());
        expect(screen.getByText("2 selected")).toBeInTheDocument();
        expect(checkbox(rows[2].email)).not.toBeChecked();
        expect(checkbox(rows[1].email)).toBeChecked();
        expect(checkbox(rows[3].email)).toBeChecked();
        expect(warmupStart).not.toHaveBeenCalledWith("julie", "start");

        warmupUpdate.mockReset().mockResolvedValue({});
        warmupStart.mockReset().mockResolvedValue({});
        fireEvent.click(screen.getByRole("button", { name: "Start warmup" }));
        fireEvent.click(within(screen.getByRole("dialog", { name: "Start warmup" })).getByRole("button", { name: "Start warmup" }));
        await waitFor(() => expect(screen.queryByRole("dialog", { name: "Start warmup" })).not.toBeInTheDocument());
        expect(warmupUpdate).toHaveBeenCalledTimes(2);
        expect(warmupStart).toHaveBeenCalledTimes(2);
        expect(warmupStart).toHaveBeenCalledWith("julie", "start");
        expect(warmupStart).toHaveBeenCalledWith("kavya", "start");
        expect(screen.queryByText(/\d+ selected/)).not.toBeInTheDocument();
    });

    it("keeps that order when a specific tag returns rows in creation order", async () => {
        await renderPage("serveblink");
        expect(orderedEmails()).toEqual(["ananya@serveblink.example", "julie@serveblink.example", "kavya@serveblink.example"]);
        expect(rows.map((row) => row.id)).toEqual(["sara", "kavya", "ananya", "julie"]);
    });

    it("honors explicit ascending and descending column sorts with a tag selected", async () => {
        await renderPage("serveblink");
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(orderedEmails()).toEqual(["ananya@serveblink.example", "julie@serveblink.example", "kavya@serveblink.example"]);
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(orderedEmails()).toEqual(["kavya@serveblink.example", "julie@serveblink.example", "ananya@serveblink.example"]);
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(orderedEmails()).toEqual(["ananya@serveblink.example", "julie@serveblink.example", "kavya@serveblink.example"]);
    });

    it("preserves grouped order through All Accounts, a tag, and back to All Accounts", async () => {
        await renderPage();
        const all = orderedEmails();
        fireEvent.click(screen.getByRole("button", { name: "All accounts" }));
        fireEvent.click(screen.getByRole("menuitem", { name: "Serveblink.com" }));
        await waitFor(() => expect(orderedEmails()).toEqual(all.filter((email) => email?.endsWith("@serveblink.example"))));
        fireEvent.click(screen.getByRole("button", { name: "Serveblink.com" }));
        fireEvent.click(screen.getByRole("menuitem", { name: "All accounts" }));
        await waitFor(() => expect(orderedEmails()).toEqual(all));
    });

    it("retains an explicit column sort when changing tags", async () => {
        await renderPage();
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        const all = orderedEmails();
        fireEvent.click(screen.getByRole("button", { name: "All accounts" }));
        fireEvent.click(screen.getByRole("menuitem", { name: "Serveblink.com" }));
        await waitFor(() => expect(orderedEmails()).toEqual(all.filter((email) => email?.endsWith("@serveblink.example"))));
        expect(screen.getByRole("columnheader", { name: "Mailbox" })).toHaveAttribute("aria-sort", "descending");
    });
});

describe("Cloud warmup values", () => {
    beforeEach(() => { sessionStorage.clear(); statusState.isLoading = statusState.isFetching = statusState.isError = statusState.cloudLoading = statusState.cloudUnavailable = false; });
    afterEach(() => { cleanup(); statusState.cloudConnected = false; cloudRows.clear(); });

    it("sorts the Warmup column by the displayed Cloud counts without local warmup anchors", async () => {
        statusState.data = rows.map(measuredStatus);
        statusState.cloudConnected = true;
        setCloudRows(rows.map((row, i) => ({ id: row.id, enrolled: true, cloud: { sent_today: [1, 9, 4, 2][i], health: { state: "healthy" }, warmup: { enabled: true, paused: false, target_volume: 10 } } } as CloudLinkMailboxRow)));
        await renderPage();
        fireEvent.click(screen.getByTitle("Sort by Warmup"));
        expect(orderedEmails()).toEqual(["kavya@serveblink.example", "ananya@serveblink.example", "julie@serveblink.example", "sara@virevow.example"]);
    });

    it("keeps filtered health totals separate from the workspace Cloud inventory", async () => {
        statusState.data = rows.map(measuredStatus);
        statusState.cloudConnected = true;
        setCloudRows(rows.map((row) => ({ id: row.id, enrolled: true, cloud: { sent_today: 5, health: { state: "healthy" }, warmup: { enabled: true, paused: false, target_volume: 10 } } } as CloudLinkMailboxRow)));
        await renderPage("serveblink");
        const warming = screen.getAllByText("Warming", { selector: "span" })[0].parentElement?.parentElement;
        expect(warming).toHaveTextContent("3");
        expect(orderedEmails()).toHaveLength(3);
    });

    it("isolates a missing Cloud health report to its mailbox while keeping summary counts unavailable", async () => {
        statusState.data = rows.map(measuredStatus);
        statusState.cloudConnected = true;
        setCloudRows([
            { id: rows[0].id, enrolled: true, cloud: { sent_today: 3, settings: { base: 10 }, warmup: { enabled: true, target_volume: 10 } } },
            { id: rows[1].id, enrolled: true, cloud: { sent_today: 7, settings: { base: 10 }, health: { state: "healthy" }, warmup: { enabled: true, target_volume: 10 } } },
        ] as CloudLinkMailboxRow[]);
        await renderPage();

        const rowFor = (email: string) => screen.getAllByRole("row").find((row) => row.textContent?.includes(email))!;
        expect(within(rowFor(rows[0].email)).getAllByText("Unavailable").length).toBeGreaterThan(0);
        expect(within(rowFor(rows[0].email)).queryByText("Healthy 100")).not.toBeInTheDocument();
        expect(within(rowFor(rows[1].email)).getByText("Healthy 100")).toBeInTheDocument();
        expect(within(rowFor(rows[1].email)).getAllByTitle(/7 of 10 warmup emails sent today/).length).toBeGreaterThan(0);
        expect(within(rowFor(rows[2].email)).getByText("Healthy 100")).toBeInTheDocument();
        const healthy = screen.getAllByText("Healthy", { selector: "span" })[0].parentElement?.parentElement;
        expect(healthy).toHaveTextContent("Unavailable");
    });

    it.each([false, true])("uses Resume for a Cloud warmup that is off, and disables lifecycle actions without a report (%s)", async (missing) => {
        statusState.data = rows.map(measuredStatus);
        statusState.cloudConnected = true;
        setCloudRows(rows.map((row) => ({ id: row.id, enrolled: true, cloud: missing ? null : { sent_today: 0, health: { state: "healthy" }, settings: { base: 10 }, warmup: null } } as CloudLinkMailboxRow)));
        await renderPage();
        fireEvent.click(within(screen.getAllByRole("row")[1]).getByRole("button", { name: "Warmup actions" }));
        if (missing) expect(screen.getByRole("menuitem", { name: "Cloud warmup status unavailable" })).toBeDisabled();
        else expect(screen.getByRole("menuitem", { name: "Resume in Warmbly Cloud" })).toBeEnabled();
    });

    it("holds a mailbox whose credential stayed on this server out of the Cloud lifecycle action", async () => {
        statusState.data = rows.map(measuredStatus);
        statusState.cloudConnected = true;
        setCloudRows([{ id: rows[0].id, enrolled: true, executor: "instance", cloud: {
            sent_today: 5, health: { state: "healthy" }, settings: { base: 10 }, warmup: { enabled: true, paused: false },
        } } as CloudLinkMailboxRow]);
        await renderPage();
        const row = screen.getAllByRole("row").find((element) => element.textContent?.includes(rows[0].email))!;
        fireEvent.click(within(row).getByRole("button", { name: "Warmup actions" }));
        expect(screen.getByRole("menuitem", { name: "Paused until Cloud holds its credential" })).toBeDisabled();
        expect(screen.getByRole("menuitem", { name: "Remove from Warmbly Cloud" })).toBeEnabled();
    });

    it.each(["cloudLoading", "cloudUnavailable"] as const)("offers no local warmup action while Cloud ownership is %s", async (unknown) => {
        statusState.data = rows.map(measuredStatus);
        statusState[unknown] = true;
        await renderPage();
        fireEvent.click(within(screen.getAllByRole("row")[1]).getByRole("button", { name: "Warmup actions" }));
        expect(screen.queryByRole("menuitem", { name: "Start warmup" })).not.toBeInTheDocument();
        expect(screen.queryByRole("menuitem", { name: "Warm in Warmbly Cloud" })).not.toBeInTheDocument();
        expect(screen.getByRole("menuitem", { name: "Warmup settings" })).toBeInTheDocument();
    });

    it("refreshes Cloud reports after a partially successful bulk pause without a socket", async () => {
        statusState.data = rows.map(measuredStatus);
        statusState.cloudConnected = true;
        setCloudRows(rows.map((row) => ({ id: row.id, enrolled: true, cloud: { sent_today: 0, health: { state: "healthy" }, settings: { base: 10 }, warmup: { enabled: true, paused: false } } } as CloudLinkMailboxRow)));
        bulkWarmup.mockImplementation(async (ids: string[]) => {
            const results = ids.map((id) => ({ id, ok: id !== "sara", code: id === "sara" ? "cloud_unavailable" : undefined }));
            return { succeeded: results.filter((r) => r.ok).length, failed: results.filter((r) => !r.ok).length, results };
        });
        const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
        client.setQueryData(["organizations", "current"], { id: "workspace" });
        const observed = vi.fn();
        await renderPage("", client, observed);
        await waitFor(() => expect(observed).toHaveBeenCalledOnce());
        fireEvent.click(within(screen.getAllByRole("row")[0]).getByRole("checkbox"));
        fireEvent.click(screen.getByRole("button", { name: "Pause warmup" }));
        await waitFor(() => expect(bulkWarmup).toHaveBeenCalledWith(rows.map((row) => row.id), "pause"));
        await waitFor(() => expect(observed).toHaveBeenCalledTimes(2));
    });
});

describe("mailbox status while account and Cloud checks settle", () => {
    beforeEach(() => {
        sessionStorage.clear();
        vi.spyOn(window, "scrollTo").mockImplementation(() => {});
        statusState.data = [];
        statusState.observations = [];
        statusState.isLoading = false;
        statusState.isFetching = false;
        statusState.isError = false;
        statusState.cloudLoading = false;
        statusState.cloudUnavailable = false;
        statusState.emailsLoading = false;
        statusState.emailsError = false;
        statusState.emailsIncomplete = false;
    });
    afterEach(() => { cleanup(); vi.restoreAllMocks(); });

    it("keeps reported Cloud and local health visible when another Cloud mailbox has no report", async () => {
        statusState.cloudConnected = true;
        statusState.data = rows.map(measuredStatus);
        for (const row of rows.slice(0, 2)) {
            cloudRows.set(row.id, { id: row.id, email: row.email, name: row.name, provider: row.provider, status: "active", enrolled: true, managed: false });
        }
        const reported = cloudRows.get(rows[1].id)!;
        reported.cloud = {
            remote_id: "reported-cloud-mailbox", email_account_id: reported.id, email: reported.email,
            name: reported.name, provider: reported.provider, status: "active", enrolled_at: new Date(),
            managed: false, sent_today: 7, sent_7d: 7, replied_7d: 0, spam_placed_7d: 0, auth_state: "active",
            warmup: { enabled: true, paused: false, started_at: new Date(), current_volume: 7, target_volume: 20, max_volume: 40, reply_rate: 30, days_active: 1 },
            health: { state: "healthy", score: 100, spam_score: 0 },
            settings: { base: 20, max: 40, increase: 2, reply_rate: 30, start_time: "09:00", end_time: "17:00", days: 31, timezone: "UTC" },
        };
        await renderPage();
        const mailboxRow = (email: string) => screen.getAllByRole("row").find((row) => row.textContent?.includes(email))!;
        expect(within(mailboxRow(rows[0].email)).getAllByText("Unavailable").length).toBeGreaterThan(0);
        expect(within(mailboxRow(rows[0].email)).queryByText("Healthy 100")).not.toBeInTheDocument();
        expect(within(mailboxRow(rows[1].email)).getByText("Healthy 100")).toBeInTheDocument();
        expect(within(mailboxRow(rows[1].email)).getAllByTitle(/7 of 20 warmup emails sent today, reported by Warmbly Cloud/).length).toBeGreaterThan(0);
        expect(within(mailboxRow(rows[2].email)).getByText("Healthy 100")).toBeInTheDocument();
        expect(screen.getAllByText("Unavailable").length).toBeGreaterThan(1);
    });

    it("keeps summary measurements pending until the mailbox inventory loads", async () => {
        statusState.emailsLoading = true;
        await renderPage();
        expect(screen.getAllByText("Checking…").length).toBeGreaterThanOrEqual(4);
        expect(screen.queryByText("Healthy 100")).not.toBeInTheDocument();
    });

    it("shows failed or partial mailbox inventory as unavailable rather than measured zeros", async () => {
        statusState.emailsError = true;
        await renderPage();
        expect(screen.getAllByText("Unavailable").length).toBeGreaterThanOrEqual(4);
        expect(screen.getAllByText("Mailboxes unavailable").length).toBeGreaterThan(0);
        expect(screen.queryByText("No email accounts yet")).not.toBeInTheDocument();
        expect(screen.queryByText("0 mailboxes")).not.toBeInTheDocument();
        cleanup();

        statusState.emailsError = false;
        statusState.emailsIncomplete = true;
        statusState.data = rows.map(measuredStatus);
        await renderPage();
        expect(screen.getAllByText("Unavailable").length).toBeGreaterThanOrEqual(4);
    });

    it("does not show Idle or Healthy while Cloud and account status are loading, then shows the real error", async () => {
        statusState.cloudLoading = true;
        statusState.data = rows.map(measuredStatus);
        await renderPage();
        expect(screen.getAllByText("Checking…").length).toBeGreaterThan(4);
        expect(screen.queryByText("Idle")).not.toBeInTheDocument();
        expect(screen.queryByText("Healthy 100")).not.toBeInTheDocument();
        expect(screen.queryByTitle("0 of 50 campaign emails sent today")).not.toBeInTheDocument();

        statusState.cloudLoading = false;
        statusState.data[0] = { ...measuredStatus(rows[0]), health: { status: "error", score: 40 }, errors: [{ id: "error-1", error_code: "PROVIDER_UNAVAILABLE", severity: "critical", title: "Provider unavailable", message: "Provider refused the last attempt", created_at: new Date("2026-10-09T00:00:00Z") }] };
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        const sara = screen.getAllByRole("row").find((row) => row.textContent?.includes(rows[0].email));
        expect(sara).toBeDefined();
        expect(within(sara!).getByText("Issue 40")).toBeInTheDocument();
        expect(within(sara!).getAllByText("Error").length).toBeGreaterThan(0);
    });

    it("leaves partial, stale and failed status checks unknown instead of counting them healthy", async () => {
        statusState.data = [measuredStatus(rows[0])];
        statusState.isFetching = true;
        await renderPage();
        expect(screen.queryByText("Healthy 100")).not.toBeInTheDocument();
        expect(screen.getByText("Last observed: Healthy 100")).toBeInTheDocument();
        expect(screen.getByTitle("0 of 50 campaign emails sent today")).toBeInTheDocument();
        statusState.isFetching = false;
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(screen.getAllByText("Unavailable").length).toBeGreaterThan(0);
        statusState.isError = true;
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(screen.queryByText("Healthy 100")).not.toBeInTheDocument();
        expect(screen.getByText("Last observed: Healthy 100")).toBeInTheDocument();
        expect(screen.getByTitle("0 of 50 campaign emails sent today")).toBeInTheDocument();
    });

    it.each(["isFetching", "isError"] as const)("retains cached row metrics and marks only unconfirmed chunks stale during %s", async (state) => {
        statusState.data = rows.map(measuredStatus);
        statusState.data[0].daily_usage = { date: utcToday(), campaign_sent: 7, campaign_limit: 50 };
        statusState.observations = statusState.data.map((status) => ({ status, observedAt: Date.now(), current: true }));
        await renderPage();

        statusState[state] = true;
        statusState.observations = statusState.observations.map((observation) => ({ ...observation, current: observation.status.id !== rows[0].id }));
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        const sara = screen.getByText(rows[0].email).closest("tr");
        const kavya = screen.getByText(rows[1].email).closest("tr");
        expect(sara).not.toBeNull();
        expect(kavya).not.toBeNull();
        expect(within(sara!).getByTitle("7 of 50 campaign emails sent today")).toBeInTheDocument();
        expect(within(sara!).getByText("Last observed: Healthy 100")).toBeInTheDocument();
        expect(within(sara!).queryByText("Checking…")).not.toBeInTheDocument();
        expect(within(kavya!).getByText("Healthy 100")).toBeInTheDocument();
        expect(within(kavya!).queryByText("Last observed: Healthy 100")).not.toBeInTheDocument();
    });

    it("withholds prior-day campaign totals after UTC midnight until current usage arrives", async () => {
        vi.useFakeTimers({ toFake: ["Date"] });
        vi.setSystemTime(new Date("2026-11-01T19:59:59-04:00"));
        try {
            statusState.data = rows.map(measuredStatus);
            statusState.data[0].daily_usage = { date: "2026-11-01", campaign_sent: 49, campaign_limit: 50 };
            await renderPage();
            expect(screen.getByTitle("49 of 50 campaign emails sent today")).toBeInTheDocument();

            vi.setSystemTime(new Date("2026-11-01T20:00:01-04:00"));
            statusState.isError = true;
            statusState.data = statusState.data.map((status) => status.id === rows[1].id ? { ...status, daily_usage: { date: "2026-11-02", campaign_sent: 2, campaign_limit: 50 } } : status);
            fireEvent.click(screen.getByRole("button", { name: /^Sent today/ }));
            expect(screen.queryByTitle("49 of 50 campaign emails sent today")).not.toBeInTheDocument();
            expect(screen.getByTitle("2 of 50 campaign emails sent today")).toBeInTheDocument();
            expect(orderedEmails()[0]).toBe(rows[1].email);
            expect(statusState.data[0].daily_usage?.campaign_sent).toBe(49);

            statusState.isError = false;
            statusState.data = [{ ...measuredStatus(rows[0]), daily_usage: { date: "2026-11-02", campaign_sent: 1, campaign_limit: 50 } }];
            fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
            expect(screen.getByTitle("1 of 50 campaign emails sent today")).toBeInTheDocument();
        } finally {
            vi.useRealTimers();
        }
    });

    it.each(["revoked", "inactive"])("keeps inventory %s status authoritative when account measurements are stale", async (status) => {
        const original = rows[0].status;
        rows[0].status = status;
        try {
            statusState.data = rows.map(measuredStatus);
            statusState.isError = true;
            await renderPage();
            const mailbox = within(screen.getByText(rows[0].email).closest("tr")!);
            const label = status === "revoked" ? "Reconnect" : "Off";
            expect(mailbox.getAllByText(label).length).toBeGreaterThan(0);
            expect(mailbox.queryByText(`Last observed: ${label}`)).not.toBeInTheDocument();
        } finally {
            rows[0].status = original;
        }
    });

    it("says why Warmbly switched off a mailbox whose server stayed unreachable", async () => {
        const original = rows[0].status;
        rows[0].status = "inactive";
        try {
            const notice = { id: "notice", error_code: "MAILBOX_UNREACHABLE", severity: "CRITICAL", title: "Switched off: server unreachable", message: "Warmbly could not connect to this mailbox's mail server for 3 days.", action_required: "Switch the mailbox back on once its server accepts connections", created_at: new Date() };
            statusState.data = [{ ...measuredStatus(rows[0]), errors: [notice] }];
            await renderPage();
            const mailbox = within(screen.getByText(rows[0].email).closest("tr")!);
            expect(mailbox.getAllByText("Off").length).toBeGreaterThan(0);
            expect(mailbox.getAllByTitle(`${notice.message} ${notice.action_required}`).length).toBeGreaterThan(0);
        } finally {
            rows[0].status = original;
        }
    });

    it("keeps a retained issue ahead of cached healthy data until a fresh recovery arrives", async () => {
        const failed = { ...measuredStatus(rows[0]), health: { status: "error", score: 40 } } satisfies AccountStatus;
        statusState.data = [failed];
        statusState.observations = [{ status: failed, observedAt: Date.now(), current: true }];
        await renderPage();

        const recovered = measuredStatus(rows[0]);
        statusState.data = [recovered];
        statusState.isError = true;
        statusState.observations = [{ status: recovered, observedAt: Date.now() + 1, current: false }];
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(screen.getAllByText("Last reported issue").length).toBeGreaterThan(0);
        expect(screen.getByText("Last observed: Issue 40")).toBeInTheDocument();
        expect(screen.queryByText("Last observed: Healthy 100")).not.toBeInTheDocument();
        expect(screen.getByTitle("0 of 50 campaign emails sent today")).toBeInTheDocument();

        statusState.isError = false;
        statusState.observations = [{ status: recovered, observedAt: Date.now() + 2, current: true }];
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        await waitFor(() => expect(screen.queryAllByText("Last reported issue")).toHaveLength(0));
        expect(screen.getByText("Healthy 100")).toBeInTheDocument();
    });

    it("does not assume local-only health when the Cloud connection lookup failed", async () => {
        statusState.cloudUnavailable = true;
        statusState.data = rows.map(measuredStatus);
        statusState.data[0] = { ...measuredStatus(rows[0]), health: { status: "error", score: 40 }, errors: [{ id: "error-1", error_code: "PROVIDER_UNAVAILABLE", severity: "critical", title: "Provider unavailable", message: "Provider refused the last attempt", created_at: new Date("2026-10-09T00:00:00Z") }] };
        await renderPage();
        expect(screen.queryByText("Healthy 100")).not.toBeInTheDocument();
        const sara = screen.getAllByRole("row").find((row) => row.textContent?.includes(rows[0].email));
        expect(within(sara!).getByText("Last observed: Issue 40")).toBeInTheDocument();
        expect(screen.getAllByText("Unavailable").length).toBeGreaterThan(0);
    });

    it("retains a recently observed error as historical evidence while refreshing, then clears it on a fresh result", async () => {
        statusState.data = rows.map(measuredStatus);
        statusState.data[0] = { ...measuredStatus(rows[0]), health: { status: "error", score: 40 }, errors: [{ id: "error-1", error_code: "PROVIDER_UNAVAILABLE", severity: "critical", title: "Provider unavailable", message: "Provider refused the last attempt", created_at: new Date("2026-10-09T00:00:00Z") }] };
        statusState.observations = statusState.data.map((status) => ({ status, observedAt: Date.now(), current: true }));
        await renderPage();
        expect(screen.getByText("Issue 40")).toBeInTheDocument();
        statusState.isFetching = true;
        statusState.observations = statusState.observations.map((observation) => ({ ...observation, current: false }));
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(screen.getAllByText("Last reported issue").length).toBeGreaterThan(0);
        expect(screen.getByText("Last observed: Issue 40")).toBeInTheDocument();
        expect(screen.getAllByTitle("0 of 50 campaign emails sent today")).toHaveLength(rows.length);

        statusState.isFetching = false;
        statusState.cloudLoading = true;
        statusState.data = [];
        statusState.observations = [];
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(screen.getAllByText("Last reported issue").length).toBeGreaterThan(0);

        statusState.data = rows.map(measuredStatus);
        statusState.observations = statusState.data.map((status) => ({ status, observedAt: Date.now(), current: true }));
        statusState.cloudLoading = false;
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        await waitFor(() => expect(screen.queryAllByText("Last reported issue")).toHaveLength(0));
        expect(screen.getAllByText("Healthy 100").length).toBeGreaterThan(0);
    });

    it.each([
        { severity: "critical", health: "error", label: "Error" },
        { severity: "warning", health: "warning", label: "Retrying" },
    ] as const)("keeps expired cached $label reports visibly unconfirmed", async ({ severity, health, label }) => {
        statusState.data = rows.map(measuredStatus);
        statusState.data[0] = { ...measuredStatus(rows[0]), health: { status: health, score: 40 }, errors: [{ id: "error-1", error_code: "PROVIDER_UNAVAILABLE", severity, title: "Provider unavailable", message: "Provider refused the last attempt", created_at: new Date("2026-10-09T00:00:00Z") }] };
        const observedAt = Date.now();
        statusState.observations = statusState.data.map((status) => ({ status, observedAt, current: true }));
        await renderPage();
        statusState.isFetching = true;
        statusState.observations = statusState.observations.map((observation) => ({ ...observation, current: false }));
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(screen.getAllByText("Last reported issue").length).toBeGreaterThan(0);
        const clock = vi.spyOn(Date, "now").mockReturnValue(observedAt + 5 * 60_000 + 1);
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(screen.queryAllByText("Last reported issue")).toHaveLength(0);
        const mailbox = within(screen.getByText(rows[0].email).closest("tr")!);
        expect(mailbox.getAllByText(`Last observed: ${label}`).length).toBeGreaterThan(0);
        expect(mailbox.queryByText(label)).not.toBeInTheDocument();
        expect(mailbox.getAllByTitle("Last observed: Provider unavailable. Current status unconfirmed.").length).toBeGreaterThan(0);
        clock.mockRestore();
    });

    it("does not resurrect a recovered mailbox's old issue when another mailbox is missing", async () => {
        statusState.data = rows.map(measuredStatus);
        statusState.data[0] = { ...measuredStatus(rows[0]), health: { status: "error", score: 40 }, errors: [{ id: "error-1", error_code: "PROVIDER_UNAVAILABLE", severity: "critical", title: "Provider unavailable", message: "Provider refused the last attempt", created_at: new Date("2026-10-09T00:00:00Z") }] };
        statusState.observations = statusState.data.map((status) => ({ status, observedAt: Date.now(), current: true }));
        await renderPage();
        statusState.data = [measuredStatus(rows[0])];
        statusState.observations = statusState.data.map((status) => ({ status, observedAt: Date.now(), current: true }));
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        await waitFor(() => expect(screen.getByText("Healthy 100")).toBeInTheDocument());
        statusState.isFetching = true;
        statusState.observations = statusState.observations.map((observation) => ({ ...observation, current: false }));
        fireEvent.click(screen.getByRole("button", { name: "Mailbox" }));
        expect(screen.queryAllByText("Last reported issue")).toHaveLength(0);
        expect(screen.queryByText("Last observed: Issue 40")).not.toBeInTheDocument();
    });

    it("counts a mailbox slowed by its warmup band as warming, not as needing attention", async () => {
        const original = { ...rows[0] };
        Object.assign(rows[0], { warmup: new Date("2026-09-24T00:00:00Z"), warmup_paused_at: null, test_mode: null });
        try {
            const band = { state: "watch", score: 0, spam_score: 0, reason: "13% landed in spam", partner_mailboxes_7d: 0, partner_domains_7d: 0, partner_organizations_7d: 0, received_7d: 0, senders_7d: 0 } as const;
            statusState.data = rows.map(measuredStatus);
            statusState.data[0] = { ...measuredStatus(rows[0]), health: { status: "warning", score: 87, issues: ["Warmup reputation needs watching"] }, warmup_health: band };
            statusState.observations = statusState.data.map((status) => ({ status, observedAt: Date.now(), current: true }));
            await renderPage();
            expect(screen.getByText("1 slowed")).toBeInTheDocument();
            expect(screen.getByText("Needs attention").parentElement).toHaveTextContent(/^Needs attention0$/);
        } finally {
            Object.keys(rows[0]).forEach((key) => delete (rows[0] as unknown as Record<string, unknown>)[key]);
            Object.assign(rows[0], original);
        }
    });
});
