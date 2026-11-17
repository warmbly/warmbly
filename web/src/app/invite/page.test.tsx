import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import {
    createMemoryHistory,
    createRootRoute,
    createRoute,
    createRouter,
    Outlet,
    RouterProvider,
} from "@tanstack/react-router";
import { parseSearch, stringifySearch } from "@/lib/routerSearch";
import InviteAcceptPage from "./page";

const mocks = vi.hoisted(() => ({
    loggedIn: false,
    registration: "invite_only",
    signedInEmail: "other@example.test",
    accept: vi.fn(),
    logout: vi.fn(),
    refetchOrganizations: vi.fn(),
    switchOrganization: vi.fn(),
    setOrganizations: vi.fn(),
    setCurrentOrganization: vi.fn(),
}));

vi.mock("@/lib/helper/getToken", () => ({
    default: () => mocks.loggedIn ? { access_token: "fake-access-token" } : null,
}));
vi.mock("@/lib/api/hooks/app/organizations/usePreviewInvitation", () => ({
    default: () => ({
        data: {
            organization_name: "Example workspace",
            email: "invitee@example.test",
            roles: [],
            expired: false,
        },
        isPending: false,
        isError: false,
    }),
}));
vi.mock("@/lib/api/hooks/app/organizations/useAcceptInvitation", () => ({
    default: () => ({ isPending: false, mutateAsync: mocks.accept }),
}));
vi.mock("@/lib/api/hooks/app/organizations/useOrganizations", () => ({
    default: () => ({ refetch: mocks.refetchOrganizations }),
}));
vi.mock("@/lib/api/hooks/app/organizations/useSwitchOrganization", () => ({
    default: () => ({ mutateAsync: mocks.switchOrganization }),
}));
vi.mock("@/lib/api/hooks/auth/useAuthConfig", () => ({
    default: () => ({ config: { registration: mocks.registration } }),
}));
vi.mock("@/lib/api/hooks/auth/useUser", () => ({
    default: () => ({
        data: mocks.loggedIn ? { email: mocks.signedInEmail } : undefined,
        isPending: false,
        isFetching: false,
    }),
}));
vi.mock("@/lib/api/hooks/auth/useLogout", () => ({
    default: () => ({ isPending: false, mutateAsync: mocks.logout }),
}));
vi.mock("@/stores", () => ({
    useAppStore: (select: (state: {
        setOrganizations: typeof mocks.setOrganizations;
        setCurrentOrganization: typeof mocks.setCurrentOrganization;
    }) => unknown) => select({
        setOrganizations: mocks.setOrganizations,
        setCurrentOrganization: mocks.setCurrentOrganization,
    }),
}));
vi.mock("@/components/svg", () => ({ Logo: () => null }));

const invitationToken = "fake-invitation-token";
const invitedEmail = "invitee@example.test";
const invitationPath = `/invite?token=${invitationToken}`;

beforeEach(() => {
    vi.clearAllMocks();
    mocks.loggedIn = false;
    mocks.registration = "invite_only";
    mocks.signedInEmail = "other@example.test";
    mocks.logout.mockResolvedValue(undefined);
    vi.spyOn(window, "scrollTo").mockImplementation(() => {});
});

afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
});

async function mount() {
    // Keep the real Link and search serialization, with only in-memory routes
    // and mocked data. No browser session, invitation, or API is accessed.
    const root = createRootRoute({
        component: Outlet,
        validateSearch: (search: Record<string, unknown>) => search,
    });
    const invite = createRoute({ getParentRoute: () => root, path: "/invite", component: InviteAcceptPage });
    const login = createRoute({ getParentRoute: () => root, path: "/auth/login", component: () => null });
    const register = createRoute({ getParentRoute: () => root, path: "/auth/register", component: () => null });
    const router = createRouter({
        routeTree: root.addChildren([invite, login, register]),
        history: createMemoryHistory({ initialEntries: [invitationPath] }),
        parseSearch,
        stringifySearch,
    });
    render(<RouterProvider router={router} />);
    await act(async () => { await router.load(); });
    return router;
}

function authLink(pathname: string): HTMLAnchorElement {
    const link = screen.getAllByRole("link").find((element) =>
        new URL(element.getAttribute("href") ?? "", "https://example.test").pathname === pathname,
    );
    expect(link).toBeDefined();
    return link as HTMLAnchorElement;
}

function linkSearch(link: HTMLAnchorElement) {
    return new URL(link.href).searchParams;
}

describe("invitation authentication context", () => {
    it("carries the invited address and token into account creation", async () => {
        const router = await mount();
        const link = authLink("/auth/register");
        expect(linkSearch(link).get("invite")).toBe(invitationToken);
        expect(linkSearch(link).get("email")).toBe(invitedEmail);
        expect(linkSearch(link).get("next")).toBe("/app/emails");
        expect(mocks.accept).not.toHaveBeenCalled();

        fireEvent.click(link);
        await waitFor(() => expect(router.state.location.pathname).toBe("/auth/register"));
        expect(router.state.location.search).toMatchObject({
            invite: invitationToken,
            email: invitedEmail,
            next: "/app/emails",
        });
    });

    it("keeps signup available and returns an existing sign-in to the pending invitation", async () => {
        const router = await mount();
        const link = authLink("/auth/login");
        expect(linkSearch(link).get("invite")).toBe(invitationToken);
        expect(linkSearch(link).get("email")).toBe(invitedEmail);
        expect(linkSearch(link).get("next")).toBe(invitationPath);

        fireEvent.click(link);
        await waitFor(() => expect(router.state.location.pathname).toBe("/auth/login"));
        expect(router.state.location.search).toMatchObject({
            invite: invitationToken,
            email: invitedEmail,
            next: invitationPath,
        });
        expect(mocks.accept).not.toHaveBeenCalled();
    });

    it("preserves invitation context when switching away from another account", async () => {
        mocks.loggedIn = true;
        const router = await mount();

        fireEvent.click(screen.getByRole("button", { name: /switch account/i }));

        await waitFor(() => expect(router.state.location.pathname).toBe("/auth/login"));
        expect(mocks.logout).toHaveBeenCalledOnce();
        expect(router.state.location.search).toMatchObject({
            invite: invitationToken,
            email: invitedEmail,
            next: invitationPath,
        });
        expect(mocks.accept).not.toHaveBeenCalled();
    });

    it("does not offer signup when registration is fully closed", async () => {
        mocks.registration = "true";
        await mount();

        const paths = screen.getAllByRole("link").map((link) =>
            new URL(link.getAttribute("href") ?? "", "https://example.test").pathname,
        );
        expect(paths).not.toContain("/auth/register");
        const search = linkSearch(authLink("/auth/login"));
        expect(search.get("invite")).toBe(invitationToken);
        expect(search.get("email")).toBe(invitedEmail);
        expect(search.get("next")).toBe(invitationPath);
    });
});
