import React from "react";
import { SearchInput } from "@/components/ui/field";
import useDebouncedValue from "@/hooks/useDebouncedValue";
import {
    PopoverMenu,
    PopoverMenuContent,
    PopoverMenuItem,
    PopoverMenuTrigger,
    SelectButton,
} from "@/components/ui/popover-menu";
import useCampaigns from "@/lib/api/hooks/app/campaigns/useCampaigns";

// CampaignPicker — house-theme PopoverMenu campaign selector backed by the
// existing campaigns list query. Single-select with an explicit "None". Shared
// by the sheet sync wizard and the automation builder's campaign actions.
export default function CampaignPicker({
    campaignId,
    campaignName,
    onChange,
    noneLabel = "No campaign",
    className = "w-full",
}: {
    campaignId: string | null;
    campaignName: string;
    onChange: (id: string | null, name: string) => void;
    noneLabel?: string;
    className?: string;
}) {
    const [query, setQuery] = React.useState("");
    const search = useDebouncedValue(query.trim());
    const campaigns = useCampaigns({ query: search, folder: "" });
    const searching = query.trim() !== search;
    // A saved id whose name is not cached yet (an automation reopened later)
    // resolves from the list once it loads.
    const resolved = campaignId ? campaigns.campaigns.find((c) => c.id === campaignId)?.name : undefined;
    const label = campaignId ? campaignName || resolved || "Selected campaign" : noneLabel;

    return (
        <PopoverMenu align="start" onOpenChange={(open) => { if (!open) setQuery(""); }}>
            <PopoverMenuTrigger asChild>
                <SelectButton label={label} title={label} aria-label={`Campaign · ${label}`} className={className} />
            </PopoverMenuTrigger>
            <PopoverMenuContent minWidth={280} className="w-72 max-h-[min(20rem,calc(100dvh-16px))] pt-0" aria-label="Campaigns">
                <div className="sticky top-0 bg-white px-2 py-1.5 border-b border-slate-200">
                    <SearchInput value={query} onChange={setQuery} placeholder="Search campaigns…" />
                </div>
                <PopoverMenuItem selected={!campaignId} onSelect={() => onChange(null, "")}>
                    {noneLabel}
                </PopoverMenuItem>
                {!searching && campaigns.campaigns.map((c) => (
                    <PopoverMenuItem
                        key={c.id}
                        selected={c.id === campaignId}
                        onSelect={() => onChange(c.id, c.name)}
                    >
                        <span title={c.name}>{c.name}</span>
                    </PopoverMenuItem>
                ))}
                {!searching && campaigns.isError ? (
                    <PopoverMenuItem closeOnSelect={false} onSelect={() =>
                        void (campaigns.isFetchNextPageError ? campaigns.fetchNextPage() : campaigns.refetch())
                    }>
                        Couldn’t load campaigns. Retry
                    </PopoverMenuItem>
                ) : (searching || campaigns.campaigns.length === 0) && (
                    <div role="status" className="px-3 py-2 text-[11.5px] text-slate-500 text-center">
                        {searching || campaigns.isPending ? "Loading…" : "No campaigns found."}
                    </div>
                )}
            </PopoverMenuContent>
        </PopoverMenu>
    );
}
