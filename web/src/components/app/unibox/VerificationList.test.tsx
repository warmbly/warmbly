import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { VerificationList } from "./VerificationList";
import { VerificationNotice } from "./VerificationNotice";

const api = vi.hoisted(() => ({
    request: vi.fn(),
    confirm: vi.fn(),
    restricted: false,
    canManage: true,
}));

vi.mock("@/lib/api/client/Request", () => ({ default: api.request }));
vi.mock("@/hooks/context/confirm", () => ({ useConfirm: () => ({ show: api.confirm }) }));
vi.mock("@/hooks/usePermission", () => ({
    useAccessRestricted: () => api.restricted,
    useWriteGuard: () => ({ allowed: api.canManage }),
}));
vi.mock("react-hot-toast/headless", () => ({ default: { success: vi.fn(), error: vi.fn() } }));
vi.mock("./EmailBody", () => ({ default: () => null }));
vi.mock("./MessageDetails", () => ({ default: () => null }));

function view(content: React.ReactNode) {
    const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    render(<QueryClientProvider client={client}>{content}</QueryClientProvider>);
}

function preview(id: string) {
    return {
        id, thread_id: "one-thread", email_id: "account", subject: id, internal_date: new Date(),
        from_addr: ["relay@example.org"], to_addr: ["sender@example.org"], seen: true,
    };
}

afterEach(() => {
    cleanup();
    api.request.mockReset();
    api.confirm.mockReset();
    api.restricted = false;
    api.canManage = true;
});

describe("Sender verification queue", () => {
    it("Keeps separate requests in the same thread and resolves only the selected message", async () => {
        let resolved = false;
        api.request.mockImplementation(({ method, url, params }) => {
            if (method === "POST") {
                resolved = true;
                return Promise.resolve();
            }
            if (url === "/unibox/first") {
                return Promise.resolve({ sender_verification: { pending: true, url: "https://gateway.example.org/verify?id=1" } });
            }
            if (params?.cursor === "page2" || resolved) {
                return Promise.resolve({ data: [preview("second")], pagination: { has_more: false } });
            }
            return Promise.resolve({ data: [preview("first")], pagination: { has_more: true, next_cursor: "page2" } });
        });
        view(<VerificationList onOpenScopeSheet={vi.fn()} />);
        fireEvent.click(await screen.findByText("Load more"));
        await screen.findByText("second");
        expect(screen.getAllByRole("heading", { level: 2 }).map((node) => node.textContent)).toEqual(["first", "second"]);
        expect(api.request).toHaveBeenCalledWith(expect.objectContaining({ url: "/unibox/verifications", params: { cursor: "page2" } }));
        fireEvent.click(screen.getAllByRole("button", { expanded: false })[0]);
        const link = await screen.findByRole("link", { name: /gateway.example.org/ });
        expect(link.getAttribute("href")).toBe("https://gateway.example.org/verify?id=1");
        expect(link.getAttribute("rel")).toBe("noopener noreferrer");
        link.addEventListener("click", (event) => event.preventDefault());
        fireEvent.click(link);
        expect(api.confirm).toHaveBeenCalledOnce();
        expect(resolved).toBe(false);
        await api.confirm.mock.calls[0][1]();
        await waitFor(() => expect(screen.queryByText("first")).toBeNull());
        expect(api.request).toHaveBeenCalledWith(expect.objectContaining({ method: "POST", url: "/unibox/verifications/first/resolve" }));
        expect(screen.getByText("second")).toBeTruthy();
    });

    it.each([undefined, "javascript:void(0)", "http://localhost/verify", "https://user@example.com/verify", "https://127.0.0.1/verify"])(
        "Omits a missing or unsuitable destination %s", (url) => {
            view(<VerificationNotice id="id" notice={{ pending: true, url }} />);
            expect(screen.queryByRole("link")).toBeNull();
            expect(screen.getByText("Mark resolved")).toBeTruthy();
        },
    );

    it.each([[true, true], [false, false]])("Hides resolution when restricted=%s and canManage=%s", (restricted, canManage) => {
        api.restricted = restricted;
        api.canManage = canManage;
        view(<VerificationNotice id="id" notice={{ pending: true }} />);
        expect(screen.queryByText("Mark resolved")).toBeNull();
    });
});
