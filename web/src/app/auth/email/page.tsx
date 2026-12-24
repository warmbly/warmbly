// /auth/email#id=…&secret=…: the link in a sign-in email. It finishes on the sign-in page, and only in the browser that
// asked for it, which is the one holding the matching session.

import { useEffect, useRef, useState } from "react";
import { Link, useNavigate } from "@tanstack/react-router";
import { Loader2Icon } from "lucide-react";

import { AuthHeading } from "@/components/auth/fields";
import { AUTH_QUIET } from "@/components/auth/styles";
import { emailLinkParts, findEmailSignIn } from "@/lib/emailSignIn";
import { hrefTarget } from "@/lib/routerSearch";

export default function EmailLinkPage() {
    const navigate = useNavigate();
    const [elsewhere, setElsewhere] = useState(false);
    // The effect clears the address bar, so a second run would find nothing.
    const started = useRef(false);

    useEffect(() => {
        if (started.current) return;
        started.current = true;
        const link = emailLinkParts(window.location.hash);
        window.history.replaceState(window.history.state, "", window.location.pathname);
        const pending = link && findEmailSignIn(link.id);
        if (!link || !pending) {
            setElsewhere(true);
            return;
        }
        const path = pending.create ? "/auth/register" : "/auth/login";
        navigate({ ...hrefTarget(path + pending.search), replace: true, state: { email_link: link } });
    }, [navigate]);

    if (!elsewhere) return <Loader2Icon className="size-5 animate-spin text-slate-400" />;
    return (
        <>
            <AuthHeading title="Use the code instead">
                This link only works in the browser where you started, and for ten minutes. Go back there and type the 6-digit code from the same
                email.
            </AuthHeading>
            <div className="mt-6">
                <Link to="/auth/login" className={AUTH_QUIET}>Sign in on this device</Link>
            </div>
        </>
    );
}
