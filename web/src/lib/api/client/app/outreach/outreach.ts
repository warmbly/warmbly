import type { OutreachSettings } from "@/lib/api/models/app/outreach/OutreachSettings";
import Request from "../../Request";

export async function getOutreachSettings(): Promise<OutreachSettings> {
    return await Request<OutreachSettings>({
        method: "GET",
        url: "/outreach/settings",
        authorization: true,
    });
}

// The server merges fields inside each block. Lists replace the saved list.
export async function updateOutreachSettings(settings: OutreachSettings): Promise<void> {
    await Request({
        method: "PATCH",
        url: "/outreach/settings",
        data: { settings },
        authorization: true,
    });
}
