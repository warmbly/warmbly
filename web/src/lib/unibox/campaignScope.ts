// The inbox's campaign scope: one or several campaigns, carried in the URL as a
// comma-separated `ref`. Sorted and distinct, so one selection has one address.

import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";

const UUID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;

export function normalizeCampaignIds(ids: string[]): string[] {
    return [...new Set(ids.map((id) => id.trim().toLowerCase()).filter((id) => UUID.test(id)))].sort();
}

export const campaignIdsFromRef = (ref: string | null | undefined): string[] => normalizeCampaignIds((ref ?? "").split(","));

// Both views are slices of the Inbox: mail people wrote, still waiting there.
export const campaignScopeParams = (campaignIds: string[]): UniboxSearchParams => ({
    folder: "inbox",
    automated: false,
    campaignIds,
});

export const NO_CAMPAIGN_PARAMS: UniboxSearchParams = { folder: "inbox", automated: false, noCampaign: true };

export const scopesCampaign = (p: UniboxSearchParams): boolean => !!p.campaignId || !!p.campaignIds?.length || !!p.noCampaign;
