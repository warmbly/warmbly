import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { renderToStaticMarkup } from "react-dom/server";
import { MemoryRouter, useLocation } from "react-router-dom";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { completeStoreConnect, type StoreConnection } from "@/lib/api/client/admin/store";
import type * as StoreClient from "@/lib/api/client/admin/store";
import { StoreConnectionCard } from "./IntegrationsTab";

const state = vi.hoisted(() => ({
    conn: undefined as StoreConnection | undefined,
    calls: [] as { fn: unknown; vars: unknown }[],
}));
vi.mock("@tanstack/react-query", () => ({
    useQuery: () => ({ data: state.conn, isLoading: false, isError: false, refetch: vi.fn() }),
    useMutation: (opts: { mutationFn: unknown }) => ({
        mutate: (vars: unknown) => state.calls.push({ fn: opts.mutationFn, vars }),
        isPending: false,
    }),
    useQueryClient: () => ({}),
}));
vi.mock("@/lib/api/client/admin/store", async (orig) => ({
    ...(await orig<typeof StoreClient>()),
    completeStoreConnect: vi.fn(),
    startStoreConnect: vi.fn(),
}));
vi.mock("@/components/ConfirmDialog", () => ({ useConfirm: () => vi.fn() }));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

function conn(over: Partial<StoreConnection> = {}): StoreConnection {
    return {
        source: "settings",
        configured: true,
        mode: "live",
        api_url: "https://gk.example/v1/infrastructure",
        default_api_url: "https://api.graphkit.com/v1/infrastructure",
        api_key_set: true,
        webhook_secret_set: false,
        webhook_url: "https://api.example/v1/webhooks/graphkit",
        sealing_available: true,
        updated_at: "2026-11-01T00:00:00Z",
        updated_by: "user-1",
        purchases_without_connection: null,
        ...over,
    };
}

const unconnected = () => conn({ source: "none", configured: false, mode: "off", api_key_set: false, updated_at: null, updated_by: null });

function render() {
    const html = renderToStaticMarkup(
        <MemoryRouter initialEntries={["/health?tab=integrations"]}>
            <StoreConnectionCard />
        </MemoryRouter>,
    );
    return new DOMParser().parseFromString(html, "text/html");
}

const buttons = (doc: Document | HTMLElement) => [...doc.querySelectorAll("button")].map((b) => b.textContent?.trim());

beforeEach(() => {
    state.conn = conn();
    state.calls = [];
});

describe("GraphKit connection card", () => {
    it("renders an environment connection read-only", () => {
        state.conn = conn({ source: "environment" });
        const doc = render();
        expect(doc.body.textContent).toContain("Configured by the environment");
        expect(doc.body.textContent).toContain("https://gk.example/v1/infrastructure");
        expect(doc.querySelector("input[type=password]")).toBeNull();
        expect(doc.querySelector("#graphkit-url")).toBeNull();
        expect(buttons(doc)).not.toContain("Save");
        expect(buttons(doc)).not.toContain("Disconnect");
        expect(buttons(doc)).not.toContain("Connect GraphKit");
    });

    it("offers Disconnect for stored settings and starts secrets empty", () => {
        const doc = render();
        expect(buttons(doc)).toContain("Disconnect");
        expect(buttons(doc)).not.toContain("Connect GraphKit");
        const secrets = [...doc.querySelectorAll<HTMLInputElement>("input[type=password]")];
        expect(secrets).toHaveLength(2);
        for (const s of secrets) expect(s.value).toBe("");
        expect(doc.querySelector<HTMLInputElement>("#graphkit-url")?.value).toBe("https://gk.example/v1/infrastructure");
        expect(doc.body.textContent).toContain("Not set");
    });

    it("leads with Connect GraphKit and keeps the key form behind a disclosure when nothing is connected", () => {
        state.conn = unconnected();
        const doc = render();
        expect(buttons(doc)).toContain("Connect GraphKit");
        expect(doc.body.textContent).toContain("Sandbox (test key)");
        const disclosure = [...doc.querySelectorAll("button")].find((b) => b.textContent?.includes("Paste an API key instead"));
        expect(disclosure?.getAttribute("aria-expanded")).toBe("false");
        expect(doc.querySelector("input[type=password]")).toBeNull();
        expect(buttons(doc)).not.toContain("Save");
    });

    it("blocks connecting without the credentials key and reports unconnected purchases", () => {
        state.conn = conn({
            ...unconnected(),
            sealing_available: false,
            purchases_without_connection: { mailboxes: 3, domains: 1 },
        });
        const doc = render();
        expect(doc.body.textContent).toContain("CREDENTIALS_ENCRYPTION_KEY must be set");
        expect(doc.body.textContent).toContain("3 mailboxes and 1 domain were bought here");
        const connect = [...doc.querySelectorAll("button")].find((b) => b.textContent?.includes("Connect GraphKit"));
        expect(connect?.hasAttribute("disabled")).toBe(true);
        expect(buttons(doc)).not.toContain("Disconnect");
    });
});

describe("returning from GraphKit", () => {
    let host: HTMLDivElement;
    let root: Root;

    function Location() {
        const loc = useLocation();
        return <output data-testid="search">{loc.search}</output>;
    }

    async function mount(search: string) {
        vi.stubGlobal("IS_REACT_ACT_ENVIRONMENT", true);
        // The checkbox measures itself; jsdom has no ResizeObserver.
        vi.stubGlobal("ResizeObserver", class { observe() {} unobserve() {} disconnect() {} });
        host = document.createElement("div");
        document.body.append(host);
        root = createRoot(host);
        await act(async () =>
            root.render(
                <MemoryRouter initialEntries={[`/health${search}`]}>
                    <StoreConnectionCard />
                    <Location />
                </MemoryRouter>,
            ),
        );
    }

    afterEach(async () => {
        await act(async () => root.unmount());
        host.remove();
        vi.unstubAllGlobals();
    });

    it("finishes an approved connection once and takes the code off the address", async () => {
        state.conn = unconnected();
        await mount("?tab=integrations&graphkit_connect=pcs_1&status=approved&code=abc");
        const finishes = state.calls.filter((c) => c.fn === completeStoreConnect);
        expect(finishes).toEqual([{ fn: completeStoreConnect, vars: { connect_session: "pcs_1", code: "abc" } }]);
        expect(host.querySelector("output")?.textContent).toBe("?tab=integrations");
    });

    it("says so when the connection was cancelled and changes nothing", async () => {
        state.conn = unconnected();
        await mount("?tab=integrations&graphkit_connect=pcs_1&status=cancelled");
        expect(host.textContent).toContain("Connection cancelled");
        expect(state.calls.filter((c) => c.fn === completeStoreConnect)).toHaveLength(0);
        expect(host.querySelector("output")?.textContent).toBe("?tab=integrations");
    });

    it("explains an expired connection", async () => {
        state.conn = unconnected();
        await mount("?tab=integrations&graphkit_connect=pcs_1&status=expired");
        expect(host.textContent).toContain("The connection expired before it was approved");
    });
});
