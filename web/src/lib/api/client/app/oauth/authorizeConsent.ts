import Request from "../../Request";

export interface AuthorizeConsentInput {
    organization_id: string;
    issuer: string;
    response_type: string;
    client_id: string;
    redirect_uri: string;
    scope: string;
    state: string;
    code_challenge: string;
    code_challenge_method: string;
    launch_campaigns?: boolean;
}

// Approves consent and returns the redirect URL (redirect_uri?code=...&state=...)
// the browser should be sent to.
export default async function authorizeConsent({ organization_id, issuer, ...consent }: AuthorizeConsentInput): Promise<{ redirect_url: string }> {
    return await Request<{ redirect_url: string }>({
        method: "POST",
        url: `/oauth/authorize`,
        // Keep the entire request nested so only a workspace-aware server can accept it.
        data: { organization_id, issuer, consent },
        authorization: true,
    });
}
