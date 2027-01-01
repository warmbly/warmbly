import Request from "../Request";
import type { AppError } from "../normalizeError";

interface CompleteOnboardingData {
    first_name: string;
    last_name: string;
    referral_source: string;
    role?: string;
    team_size?: string;
}

function submit(data: CompleteOnboardingData): Promise<void> {
    return Request<void>({
        method: "PATCH",
        url: "/auth/me/onboarding",
        data,
        authorization: true,
    })
}

// The answers every backend release accepts.
const ORIGINAL_SOURCES = ["google", "x", "reddit", "facebook", "other"];

export default async function completeOnboarding(data: CompleteOnboardingData): Promise<void> {
    try {
        await submit(data);
    } catch (e) {
        // A backend from before the newer answers refuses them; that must not keep anyone out.
        const { status, code } = e as AppError;
        if (status !== 400 || code === "invalid_name" || ORIGINAL_SOURCES.includes(data.referral_source)) throw e;
        await submit({ ...data, referral_source: "other" });
    }
}
