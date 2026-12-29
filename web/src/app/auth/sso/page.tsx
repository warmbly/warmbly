// SSO landing (/auth/sso?code=...).
//
// The identity provider redirects the browser to the backend callback, which
// completes the exchange server-side and sends the user here with a single-use
// code. This page trades that code for the session and drops the user into the
// dashboard, so a token never appears in a URL or in history.

import { useEffect, useRef, useState } from "react";
import { useNavigate } from "@tanstack/react-router";
import { useSearchParams } from "@/hooks/useSearchParams";
import { useQueryClient } from "@tanstack/react-query";
import { Loader2Icon } from "lucide-react";

import AuthButton from "@/components/auth/button";
import { AuthHeading } from "@/components/auth/fields";
import exchangeSSO from "@/lib/api/client/auth/exchangeSSO";
import { takeSSOBinding } from "@/lib/api/client/auth/beginSSO";
import getUser from "@/lib/api/client/auth/getUser";
import { saveTokens } from "@/lib/auth";
import buildError from "@/lib/helper/buildError";
import { postAuthNext, takeSSONext } from "@/lib/helper/safeNext";
import { hrefTarget } from "@/lib/routerSearch";
import type { AppError } from "@/lib/api/client/normalizeError";
import { goToPortal, takePortalHandoff } from "@/lib/portalHandoff";
import { portalHostParam } from "@/lib/portal";

export default function SSOCallbackPage() {
    const [params] = useSearchParams();
    const navigate = useNavigate();
    const queryClient = useQueryClient();
    const [error, setError] = useState("");
    // The code is single use, so React 18's double-invoked effect in dev would
    // burn it on the first run and fail on the second.
    const started = useRef(false);

    useEffect(() => {
        if (started.current) return;
        started.current = true;

        const code = params.get("code");
        if (!code) {
            setError("This sign-in link is missing its code.");
            return;
        }

        (async () => {
            const next = takeSSONext();
            // A sign-in begun for an agency portal finishes there.
            const portal = portalHostParam(takePortalHandoff()) || undefined;
            try {
                const session = await exchangeSSO(code, takeSSOBinding());

                // A provider-verified identity does not clear an enrolled
                // second factor, so this can come back as a challenge instead
                // of a session. The 2FA form lives on the login screen, which
                // picks the challenge up from history state.
                if (session.two_fa_required) {
                    if (!session.pending_token) {
                        setError("Two-factor authentication is required, but the challenge did not arrive. Try signing in again.");
                        return;
                    }
                    navigate({ to: "/auth/login", search: { next, portal }, replace: true, state: { two_fa_pending: session.pending_token } });
                    return;
                }
                // The provider's address already belongs to an account with a
                // password. Nothing is linked and no session exists until that
                // password is entered, which the login screen collects.
                if (session.link_required) {
                    if (!session.pending_token) {
                        setError("This address already has an account, but the link request did not arrive. Try signing in again.");
                        return;
                    }
                    navigate({
                        to: "/auth/login",
                        search: { next, portal },
                        replace: true,
                        state: {
                            sso_link: {
                                pending_token: session.pending_token,
                                email: session.link_email ?? "",
                                provider: session.link_provider ?? "",
                            },
                        },
                    });
                    return;
                }
                if (!session.access_token) {
                    setError("That sign-in did not return a session. Try again.");
                    return;
                }

                if (portal) {
                    await goToPortal(portal, session.access_token);
                    return;
                }
                saveTokens(session as unknown as Record<string, unknown>);
                queryClient.clear();
                try {
                    await queryClient.fetchQuery({ queryKey: ["auth", "me"], queryFn: getUser });
                } catch {
                    // UserProvider retries and redirects on a genuine failure.
                }
                navigate({ ...hrefTarget(postAuthNext(next)), replace: true });
            } catch (err) {
                setError(buildError(err as AppError));
            }
        })();
    }, [params, navigate, queryClient]);

    if (!error) return <Loader2Icon aria-label="Signing you in" className="size-5 animate-spin text-slate-400" />;
    return (
        <>
            <AuthHeading title="Sign-in failed">{error}</AuthHeading>
            <div className="mt-[30px]">
                <AuthButton type="button" onClick={() => navigate({ to: "/auth/login", replace: true })}>Back to sign in</AuthButton>
            </div>
        </>
    );
}
