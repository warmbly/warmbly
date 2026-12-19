import Request from "../../Request";
import type PremiumPoolStatus from "@/lib/api/models/app/subscription/PremiumPool";
import type { PremiumPoolPreview } from "@/lib/api/models/app/subscription/PremiumPool";

const premiumPoolURL = "/subscription/premium-pool?catalog=2";

export async function getPremiumPool(): Promise<PremiumPoolStatus> {
    return await Request<PremiumPoolStatus>({ method: "GET", url: premiumPoolURL, authorization: true });
}

export async function previewPremiumPool(size: number): Promise<PremiumPoolPreview> {
    const params = new URLSearchParams({ size: String(size) });
    return await Request<PremiumPoolPreview>({
        method: "GET",
        url: `/subscription/premium-pool/preview?${params.toString()}`,
        authorization: true,
    });
}

// Needs a fresh sign-in; the client prompts for it and retries, like a plan change.
export async function setPremiumPoolSize(data: { size: number; expected_charge_cents: number }): Promise<PremiumPoolStatus> {
    return await Request<PremiumPoolStatus>({
        method: "PUT",
        url: premiumPoolURL,
        data,
        authorization: true,
    });
}
