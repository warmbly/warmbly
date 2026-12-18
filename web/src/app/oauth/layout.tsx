// Standalone layout for the OAuth consent screen. It requires a logged-in user
// (the human granting access) but deliberately renders WITHOUT the dashboard
// chrome — a third-party app sent the browser here, so it should look like a
// focused approval page, not the app. The route's beforeLoad sends a signed-out
// visitor to login.

import { Outlet } from "@tanstack/react-router";

import ReauthModal from "@/components/app/modals/ReauthModal";

export default function OAuthLayout() {
    return (
        <main className="flex min-h-dvh w-full items-center justify-center bg-[#f2f5f6] px-3.5 py-5 font-sans tracking-[-0.012em] text-slate-900 sm:p-6 lg:p-8 dark:bg-[#0c1418]">
            <Outlet />
            {/* Approving an app needs a recent sign-in; the API client opens this prompt and retries. */}
            <ReauthModal />
        </main>
    );
}
