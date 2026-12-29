import Request from "../../Request";

export interface OAuthStartResponse {
    url: string;
    state: string;
    /** Microsoft only: the page where an administrator approves sign-in for the whole organization. */
    admin_consent_url?: string;
}

// loginHint pre-selects the account on the provider's consent screen. return: "web" sends a
// sign-in window that lost its opener back to the dashboard instead of the native app.
export default async function onboardOAuthStart(provider: "gmail" | "outlook", loginHint?: string, warmupDays?: number): Promise<OAuthStartResponse> {
    return await Request<OAuthStartResponse>({
        method: "POST",
        url: `/emails/onboarding/oauth/start`,
        data: { provider, login_hint: loginHint || undefined, warmup_days: warmupDays, return: "web" },
        authorization: true,
    });
}
