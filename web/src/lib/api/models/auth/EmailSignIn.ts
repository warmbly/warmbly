import type { Acquisition } from "@/lib/acquisition";
import type Session from "./Session";

export interface EmailSignInStart {
    email: string;
    turnstile: string;
    invite?: string;
    acquisition?: Acquisition;
}

/** What POST /auth/email/start returns; `id` names the attempt in the emailed link. */
export interface EmailSignInAttempt {
    id: string;
    session: string;
    expires_at: string;
    /** What the email carries, only from a local development backend (AUTH_SHOW_CODES). */
    dev_code?: string;
    dev_link?: string;
}

/** The code, or the secret the emailed link carries. */
export type EmailSignInProof = { code: string } | { secret: string };

export type EmailSignInVerify = EmailSignInProof & {
    session: string;
    /** Open an account when the address has none. */
    create?: boolean;
};

export type EmailSignInResult = Session & { created?: boolean };
