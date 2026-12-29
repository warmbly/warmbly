import type { EmailSignInAttempt, EmailSignInResult, EmailSignInStart, EmailSignInVerify } from "../../models/auth/EmailSignIn";
import Request from "../Request";

export async function startEmailSignIn(data: EmailSignInStart): Promise<EmailSignInAttempt> {
    return await Request<EmailSignInAttempt>({ method: "POST", url: "/auth/email/start", data });
}

export async function verifyEmailSignIn(data: EmailSignInVerify): Promise<EmailSignInResult> {
    return await Request<EmailSignInResult>({ method: "POST", url: "/auth/email/verify", data });
}
