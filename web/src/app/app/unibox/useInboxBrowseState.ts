import { useCallback, useRef, type Dispatch, type SetStateAction } from "react";
import useBrowseState from "@/hooks/useBrowseState";
import { composeInboxParams, inboxCampaignSchema, inboxListSchema, inboxUserOverrides, type InboxListState } from "@/lib/browse-inbox";
import { scopesCampaign } from "@/lib/unibox/campaignScope";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";

export default function useInboxBrowseState(scope: string, base: UniboxSearchParams, canViewCampaigns = true) {
  const [saved, setSaved] = useBrowseState<InboxListState>("unibox.list.browsing", () => ({ scope, search: "", sortBy: "newest", filters: {} }), inboxListSchema);
  // Older dashboards read the strict browsing record, so keep the campaign in its own key.
  const [campaign, setCampaign] = useBrowseState("unibox.list.campaign", null, inboxCampaignSchema);
  const keepSearch = useRef(false);
  let current = saved;
  if (saved.scope !== scope) {
    current = { scope, search: keepSearch.current ? saved.search : "", sortBy: saved.sortBy, filters: {} };
    keepSearch.current = false;
    setSaved(current);
  }
  // A scope that already decides the campaign leaves nothing for the filter to pick.
  const canFilterCampaign = canViewCampaigns && !scopesCampaign(base);
  const canRestore = canFilterCampaign && saved.scope === scope && campaign?.scope === scope;
  if (campaign && !canRestore) setCampaign(null);
  const baseParams = { ...base, sortBy: current.sortBy };
  const params = composeInboxParams(baseParams, current.filters);
  if (canRestore) params.campaignId = campaign.id;
  const setParams: Dispatch<SetStateAction<UniboxSearchParams>> = (action) => {
    const next = typeof action === "function" ? action(params) : action;
    if (next === params) return;
    if (canFilterCampaign && next.campaignId !== params.campaignId) {
      setCampaign(next.campaignId ? { scope, id: next.campaignId } : null);
    }
    const filters = inboxUserOverrides(next, baseParams);
    const sortBy = next.sortBy ?? "newest";
    setSaved((previous) => {
      if (sortBy === previous.sortBy && JSON.stringify(filters) === JSON.stringify(previous.filters)) return previous;
      return { ...previous, sortBy, filters };
    });
  };
  const setSearch = useCallback((search: string) => setSaved((previous) => previous.search === search ? previous : { ...previous, search }), [setSaved]);
  return { params, baseParams, setParams, search: current.search, setSearch, keepSearch };
}
