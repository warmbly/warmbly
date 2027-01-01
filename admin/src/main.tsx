import { StrictMode, type ReactNode } from "react";
import { createRoot } from "react-dom/client";
import "./global.css";
import {
    createBrowserRouter,
    Navigate,
    Outlet,
    RouterProvider,
    useLocation,
} from "react-router-dom";
import { MutationCache, QueryCache, QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { ReactQueryDevtools } from "@tanstack/react-query-devtools";

import "@fontsource/inter/400.css";
import "@fontsource/inter/500.css";
import "@fontsource/inter/600.css";

import { ReauthCancelledError, SessionExpiredError } from "@/lib/api/client";
import { captureException, initErrorReporting, reportsErrors } from "@/lib/observability";
import { reportFailure } from "@/lib/api/reportFailure";

import { Toaster } from "@/components/ui/sonner";
import { AppShell } from "@/components/layout/AppShell";
import { RequireAdmin } from "@/components/layout/RequireAdmin";
import { RouteError } from "@/components/layout/RouteError";

import LoginPage from "@/app/auth/LoginPage";
import DeviceApprovalPage from "@/app/auth/DeviceApprovalPage";
import AcquisitionPage from "@/app/dashboard/acquisition/AcquisitionPage";
import OverviewPage from "@/app/dashboard/OverviewPage";
import WorkersPage from "@/app/dashboard/WorkersPage";
import WorkerDetailPage from "@/app/dashboard/WorkerDetailPage";
import WorkerNewPage from "@/app/dashboard/WorkerNewPage";
import FleetPage from "@/app/dashboard/FleetPage";
import AuditPage from "@/app/dashboard/AuditPage";
import OrganizationsPage from "@/app/dashboard/OrganizationsPage";
import TestersPage from "@/app/dashboard/TestersPage";
import OrganizationDetailPage from "@/app/dashboard/OrganizationDetailPage";
import UsersPage from "@/app/dashboard/UsersPage";
import UserDetailPage from "@/app/dashboard/UserDetailPage";
import AdminsPage from "@/app/dashboard/AdminsPage";
import WarmupPage from "@/app/dashboard/WarmupPage";
import WarmupAppealsPage from "@/app/dashboard/WarmupAppealsPage";
import DeveloperAppsPage from "@/app/dashboard/DeveloperAppsPage";
import WarmupContentLayout from "@/app/dashboard/warmup-content/WarmupContentLayout";
import WarmupContentOverviewPage from "@/app/dashboard/warmup-content/OverviewPage";
import WarmupContentLibraryPage from "@/app/dashboard/warmup-content/LibraryPage";
import WarmupContentJobsPage from "@/app/dashboard/warmup-content/JobsPage";
import PlacementPage from "@/app/dashboard/PlacementPage";
import CampaignsPage from "@/app/dashboard/CampaignsPage";
import SendsPage from "@/app/dashboard/SendsPage";
import LimitRequestsPage from "@/app/dashboard/LimitRequestsPage";
import AgenciesPage from "@/app/dashboard/agencies/AgenciesPage";
import AgencyDetailPage from "@/app/dashboard/agencies/AgencyDetailPage";
import PartnersPage from "@/app/dashboard/partners/PartnersPage";
import PartnerDetailPage from "@/app/dashboard/partners/PartnerDetailPage";
import DiscountsPage from "@/app/dashboard/DiscountsPage";
import OutreachPage from "@/app/dashboard/OutreachPage";
import MailboxesPage from "@/app/dashboard/MailboxesPage";
import SyncPage from "@/app/dashboard/SyncPage";
import EventsPage from "@/app/dashboard/EventsPage";
import JobsPage from "@/app/dashboard/JobsPage";
import HealthPage from "@/app/dashboard/HealthPage";
import ConfigurationPage from "@/app/dashboard/ConfigurationPage";
import TransfersPage from "@/app/dashboard/TransfersPage";
import StorePage from "@/app/dashboard/store/StorePage";
import StoreWorkspacePage from "@/app/dashboard/store/StoreWorkspacePage";
import NotFoundPage from "@/app/dashboard/NotFoundPage";
import RealtimeManager from "@/lib/realtime/RealtimeManager";
import { RequirePermission } from "@/components/layout/RequirePermission";
import { AdminPerm } from "@/lib/auth/permissions";

// Mirror of web/src/main.tsx's tuned defaults. The admin app sees less
// traffic than the dashboard, so the staleness window is a touch wider:
//   - staleTime: 60s — counters and lists are fine for a minute
//   - gcTime: 5min  — keep navigation snappy on tab-back
//   - refetchOnWindowFocus: false — admin tabs sit in background all
//     day; we don't want a thundering herd of refetches on focus
//   - retry: 1 — same reasoning as the dashboard
const queryClient = new QueryClient({
    queryCache: new QueryCache({ onError: (error) => reportFailure(error, "query") }),
    mutationCache: new MutationCache({ onError: (error) => reportFailure(error, "mutation") }),
    defaultOptions: {
        queries: {
            staleTime: 60_000,
            gcTime: 5 * 60_000,
            refetchOnWindowFocus: false,
            refetchOnReconnect: "always",
            retry: 1,
        },
        mutations: { retry: 0 },
    },
});

// Every gated route carries the same permission bit the backend gates its
// endpoint on, with the human name RequirePermission shows on denial.
const PERM_LABELS: Record<number, string> = {
    [AdminPerm.ViewUsers]: "View users",
    [AdminPerm.ViewWorkers]: "View workers",
    [AdminPerm.ViewWarmupPool]: "View warmup pool",
    [AdminPerm.ReviewAppeals]: "Review appeals",
    [AdminPerm.ViewCampaigns]: "View campaigns",
    [AdminPerm.ViewAnalytics]: "View analytics",
    [AdminPerm.ViewAuditLogs]: "View audit logs",
    [AdminPerm.ManageSettings]: "Manage settings",
    [AdminPerm.GrantAdminAccess]: "Grant admin access",
    [AdminPerm.ViewOrganizations]: "View organizations",
};

function gated(perm: number, page: ReactNode) {
    return (
        <RequirePermission perm={perm} permissionLabel={PERM_LABELS[perm] ?? "required"}>
            {page}
        </RequirePermission>
    );
}

// Old paths that docs link. The query string travels so `?tab=` survives
// and a moved page can pin the tab it replaced.
function Redirect({ to, tab }: { to: string; tab?: string }) {
    const location = useLocation();
    const params = new URLSearchParams(location.search);
    if (tab && !params.has("tab")) params.set("tab", tab);
    const search = params.toString();
    return <Navigate to={search ? `${to}?${search}` : to} replace />;
}

const router = createBrowserRouter([
    {
        path: "/auth/login",
        element: <LoginPage />,
    },
    {
        path: "/",
        element: <RequireAdmin />,
        children: [
            {
                element: <AppShellWithKey />,
                errorElement: <RouteError />,
                children: [
                    {
                        // Pathless: a page that throws renders RouteError inside
                        // the shell instead of replacing the whole app.
                        errorElement: <RouteError />,
                        children: [
                            { index: true, element: <OverviewPage /> },
                            { path: "device", element: <DeviceApprovalPage /> },

                            // Operations
                            { path: "workers", element: gated(AdminPerm.ViewWorkers, <WorkersPage />) },
                            // Before :id so "new" isn't parsed as a worker id.
                            { path: "workers/new", element: gated(AdminPerm.ManageWorkers, <WorkerNewPage />) },
                            { path: "workers/:id", element: gated(AdminPerm.ViewWorkers, <WorkerDetailPage />) },
                            { path: "fleet", element: gated(AdminPerm.ViewWorkers, <FleetPage />) },
                            { path: "mailboxes", element: gated(AdminPerm.ViewUsers, <MailboxesPage />) },
                            { path: "sync", element: gated(AdminPerm.ViewUsers, <SyncPage />) },
                            { path: "warmup", element: gated(AdminPerm.ViewWarmupPool, <WarmupPage />) },
                            { path: "warmup/appeals", element: gated(AdminPerm.ReviewAppeals, <WarmupAppealsPage />) },
                            {
                                path: "warmup-content",
                                element: gated(AdminPerm.ViewWarmupPool, <WarmupContentLayout />),
                                children: [
                                    { index: true, element: <Navigate to="/warmup-content/overview" replace /> },
                                    { path: "overview", element: <WarmupContentOverviewPage /> },
                                    { path: "library", element: <WarmupContentLibraryPage /> },
                                    { path: "jobs", element: <WarmupContentJobsPage /> },
                                ],
                            },
                            { path: "placement", element: gated(AdminPerm.ViewWarmupPool, <PlacementPage />) },
                            { path: "campaigns", element: gated(AdminPerm.ViewCampaigns, <CampaignsPage />) },
                            { path: "sends", element: gated(AdminPerm.ViewCampaigns, <SendsPage />) },

                            // Accounts
                            { path: "users", element: gated(AdminPerm.ViewUsers, <UsersPage />) },
                            { path: "users/:id", element: gated(AdminPerm.ViewUsers, <UserDetailPage />) },
                            { path: "organizations", element: gated(AdminPerm.ViewOrganizations, <OrganizationsPage />) },
                            { path: "organizations/:id", element: gated(AdminPerm.ViewOrganizations, <OrganizationDetailPage />) },
                            { path: "limit-requests", element: gated(AdminPerm.ViewOrganizations, <LimitRequestsPage />) },
                            { path: "agencies", element: gated(AdminPerm.ViewOrganizations, <AgenciesPage />) },
                            { path: "agencies/:id", element: gated(AdminPerm.ViewOrganizations, <AgencyDetailPage />) },
                            { path: "partners", element: gated(AdminPerm.ViewOrganizations, <PartnersPage />) },
                            { path: "partners/:id", element: gated(AdminPerm.ViewOrganizations, <PartnerDetailPage />) },
                            { path: "developer-apps", element: gated(AdminPerm.ViewOrganizations, <DeveloperAppsPage />) },
                            { path: "app-listings", element: <Navigate to="/developer-apps?tab=directory" replace /> },
                            { path: "acquisition", element: gated(AdminPerm.ViewAnalytics, <AcquisitionPage />) },
                            { path: "discounts", element: gated(AdminPerm.ViewOrganizations, <DiscountsPage />) },
                            { path: "outreach", element: gated(AdminPerm.ViewOrganizations, <OutreachPage />) },
                            { path: "admins", element: gated(AdminPerm.GrantAdminAccess, <AdminsPage />) },
                            { path: "testers", element: gated(AdminPerm.ViewUsers, <TestersPage />) },

                            // Insight
                            { path: "events", element: <EventsPage /> },
                            { path: "audit", element: gated(AdminPerm.ViewAuditLogs, <AuditPage />) },
                            { path: "jobs", element: gated(AdminPerm.ViewAnalytics, <JobsPage />) },

                            // Instance
                            { path: "health", element: gated(AdminPerm.ViewAnalytics, <HealthPage />) },
                            { path: "configuration", element: gated(AdminPerm.ManageSettings, <ConfigurationPage />) },
                            { path: "transfers", element: gated(AdminPerm.ViewOrganizations, <TransfersPage />) },
                            { path: "store", element: gated(AdminPerm.ViewOrganizations, <StorePage />) },
                            { path: "store/workspaces/:orgId", element: gated(AdminPerm.ViewOrganizations, <StoreWorkspacePage />) },

                            // Retired paths that docs still link.
                            { path: "analytics", element: <Redirect to="/" /> },
                            { path: "system", element: <Redirect to="/health" tab="services" /> },
                            { path: "configuration/settings", element: <Redirect to="/configuration" tab="settings" /> },
                            { path: "configuration/notifications", element: <Redirect to="/configuration" tab="notifications" /> },
                            { path: "limits", element: <Redirect to="/configuration" tab="limits" /> },

                            { path: "*", element: <NotFoundPage /> },
                        ],
                    },
                ],
            },
        ],
    },
]);

// AppShell renders an <Outlet/> for the page. RealtimeManager is mounted
// here (inside QueryClientProvider, only for authenticated admins) so the
// admin:platform socket connects once and survives route changes.
function AppShellWithKey() {
    return (
        <>
            <RealtimeManager />
            <AppShell />
        </>
    );
}

// Tiny outlet helper exported so React-Router's typing is happy when
// we need a passthrough.
export { Outlet };

// Before the first render, so a boot failure is reported too.
initErrorReporting();

// A caught error is reported by reportRouteError below; React's console copy would report it twice.
const logCaught = (error: unknown, info: { componentStack?: string }) => {
    if (import.meta.env.DEV || !reportsErrors()) console.error(error, info.componentStack);
};

// The one report for every route's render, loader and action errors, including routes with no errorElement.
const reportRouteError = (error: unknown) => {
    if (import.meta.env.DEV || !reportsErrors()) console.error(error);
    // A lapsed session is the sign-in screen's job, and a closed confirm prompt is a choice.
    if (error instanceof SessionExpiredError || error instanceof ReauthCancelledError) return;
    captureException(error);
};

createRoot(document.getElementById("root")!, { onCaughtError: logCaught }).render(
    <StrictMode>
        <QueryClientProvider client={queryClient}>
            <RouterProvider router={router} onError={reportRouteError} />
            <Toaster position="top-center" />
            {import.meta.env.DEV && <ReactQueryDevtools initialIsOpen={false} />}
        </QueryClientProvider>
    </StrictMode>,
);
