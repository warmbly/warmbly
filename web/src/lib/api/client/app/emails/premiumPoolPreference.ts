import Request from "../../Request";
import type { PremiumPoolPreference } from "@/lib/api/models/app/subscription/PremiumPool";

export default async function setPremiumPoolPreference(
    id: string,
    preference: PremiumPoolPreference,
): Promise<{ id: string; premium_pool_preference: PremiumPoolPreference }> {
    return await Request<{ id: string; premium_pool_preference: PremiumPoolPreference }>({
        method: "PATCH",
        url: `/emails/${id}/premium-pool`,
        data: { preference },
        authorization: true,
    });
}
