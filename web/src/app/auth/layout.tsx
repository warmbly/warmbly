import React from "react";
import { Navigate, Outlet, useLocation, useMatches, useNavigate } from "@tanstack/react-router";
import { AnimatePresence, motion } from "motion/react";
import { APP_URL } from "@/lib/information";
import useBrand from "@/hooks/useBrand";
import BrandMark from "@/components/shared/BrandMark";
import getToken from "@/lib/helper/getToken";
import { currentPortal, portalHostParam } from "@/lib/portal";
import { usePortalForSignIn } from "@/lib/portalHandoff";
import { usePortalScope } from "@/hooks/usePortalScope";
import PortalSignIn from "@/components/shared/PortalSignIn";
import { AuthSurfaceContext } from "@/components/auth/surface";
import ClothPanel from "./_components/ClothPanel";

// The sign-in, sign-up, reset and onboarding pages: the form on the left and a
// moving picture on the right. An agency's portal draws its own page instead.
export default function AuthLayout({
    redirectIfAuthenticated = true,
}: { redirectIfAuthenticated?: boolean } = {}) {
    const navigate = useNavigate();
    // The rendered page's path, which changes with the Outlet rather than ahead of it.
    const pathname = useMatches({ select: (m) => m[m.length - 1]?.pathname ?? "" });
    const brand = useBrand();
    const portal = currentPortal();
    // The main address signing someone in for an agency portal draws that agency's sign-in page.
    const handoffHost = useLocation({
        select: (l) => (portal.portal ? "" : portalHostParam(new URLSearchParams(l.searchStr).get("portal"))),
    });
    const handoff = usePortalForSignIn(handoffHost);
    const agencyBrand = portal.portal ? portal.brand : (handoff.data?.brand ?? undefined);
    const scope = usePortalScope(agencyBrand);

    React.useEffect(() => {
        const receiveMessage = (event: MessageEvent) => {
            if (event.origin !== APP_URL) return;
            if (event.data?.type === "auth") navigate({ to: "/app/emails" });
        };
        window.addEventListener("message", receiveMessage);
        return () => window.removeEventListener("message", receiveMessage);
    }, [navigate]);

    // A reset link is opened from mail, often in the browser that is signed in; a portal sign-in may use another account,
    // and an emailed link knows only after opening whether it was for a portal.
    const portalHandoff = useLocation({ select: (l) => new URLSearchParams(l.searchStr).has("portal") });
    // The sign-in page clears the link from history once it has it, so the layout remembers one was opened until that page is left.
    const holdsEmailLink = useLocation({ select: (l) => !!l.state.email_link });
    const [openedEmailLink, setOpenedEmailLink] = React.useState(holdsEmailLink);
    if (holdsEmailLink && !openedEmailLink) setOpenedEmailLink(true);
    if (openedEmailLink && !holdsEmailLink && !/^\/auth\/(login|register)/.test(pathname)) setOpenedEmailLink(false);
    const opensSignedIn =
        pathname.startsWith("/auth/reset-password") || pathname.startsWith("/auth/email") || portalHandoff || holdsEmailLink || openedEmailLink;
    if (redirectIfAuthenticated && !opensSignedIn && getToken()) {
        return <Navigate to="/app/emails" replace />;
    }

    // Animate full route changes too (login → forgot password).
    // Enter only: an exiting <Outlet /> would already render the next page.
    const page = (
        <AnimatePresence initial={false}>
            <motion.div
                key={pathname}
                initial={{ opacity: 0, x: 14 }}
                animate={{ opacity: 1, x: 0 }}
                transition={{ duration: 0.32, ease: [0.16, 1, 0.3, 1] }}
            >
                <Outlet />
            </motion.div>
        </AnimatePresence>
    );

    if (agencyBrand) {
        return (
            <PortalSignIn brand={agencyBrand} scope={scope}>
                <AuthSurfaceContext value="agency">{page}</AuthSurfaceContext>
            </PortalSignIn>
        );
    }
    // Until the named portal is looked up, neither brand is drawn, so the page never shows one and then the other.
    if (handoffHost && handoff.isPending) return <div className="min-h-dvh bg-[#fbfcfd]" />;

    return (
        <div className="grid min-h-dvh bg-[#fbfcfd] text-slate-900 min-[900px]:grid-cols-2">
            <div className="flex min-w-0 flex-col px-6">
                <main className="flex flex-1 items-start justify-center pb-8 pt-[72px] min-[900px]:items-center min-[900px]:pt-14">
                    <div className="w-full max-w-[400px]">
                        <BrandMark
                            tone="inherit"
                            className="mb-[26px] flex w-fit items-center gap-[7px] [&>span]:text-[21px] [&>span]:tracking-[-0.03em] [&>svg]:-ml-[7px] [&>svg]:w-8"
                        />
                        {page}
                    </div>
                </main>
                <footer className="mx-auto flex w-full max-w-[400px] flex-wrap gap-x-[18px] gap-y-1 pb-[26px] text-[13px] text-slate-400">
                    <span>© {new Date().getFullYear()} {brand.name}</span>
                    {brand.terms_url && <a href={brand.terms_url} target="_blank" rel="noopener noreferrer" className="transition-colors hover:text-slate-700">Terms</a>}
                    {brand.privacy_url && <a href={brand.privacy_url} target="_blank" rel="noopener noreferrer" className="transition-colors hover:text-slate-700">Privacy</a>}
                </footer>
            </div>
            <ClothPanel />
        </div>
    );
}
