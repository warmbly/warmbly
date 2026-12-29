import { useQuery } from "@tanstack/react-query";
import { Link } from "@tanstack/react-router";
import { Loader2Icon } from "lucide-react";
import { DitherMeter } from "@/components/ui/dither";
import { useAccessRestricted, usePermission } from "@/hooks/usePermission";
import Request from "@/lib/api/client/Request";
import { useSocialAccounts } from "@/lib/api/hooks/app/social/useSocial";
import { allocationLabel, type SenderAllocation } from "@/lib/api/models/app/campaigns/SenderCapacity";
import { actionLabel } from "@/lib/social/channels";
import { actionPlural } from "./parts";

type SocialCapacity = {
    timezone: string;
    status: string;
    actions: { type: string; dailyLimit: number; used: number; remaining: number; weeklyLimit: number; weeklyUsed: number }[] | null;
    campaigns: {
        campaignId: string;
        name: string;
        action: string;
        priority: SenderAllocation["priority"];
        allocationMode: SenderAllocation["allocation_mode"];
        allocationWeight: number;
        reservedSlots: number;
        used: number;
        expectedToday: number;
        previousExpectedToday: number;
        nextAt: string | null;
        reason: string;
    }[] | null;
    queue: { campaignId: string; name: string; action: string; followUp: boolean; at: string }[] | null;
};

export function SocialLaunchForecast({ campaignId, accountIds }: { campaignId: string; accountIds: readonly string[] }) {
    const canRead = usePermission("MANAGE_EMAILS");
    const restricted = useAccessRestricted();
    const enabled = canRead && !restricted;
    const accounts = useSocialAccounts(enabled);
    if (!enabled) return null;
    return (
        <div className="space-y-2 text-[12px] text-slate-600">
            <p>Social estimates use each sender’s next available window and the saved campaign settings.</p>
            {accountIds.map((id) => (
                <div key={id} className="space-y-1 border-t border-slate-100 pt-2">
                    <p className="font-medium text-slate-900">{accounts.data?.data.find((a) => a.id === id)?.display_name || "Social account"}</p>
                    <SocialCapacityPanel accountId={id} campaignId={campaignId} />
                </div>
            ))}
        </div>
    );
}

export function SocialCapacityPanel({ accountId, campaignId }: { accountId: string; campaignId?: string }) {
    const q = useQuery({
        queryKey: ["social", "capacity", accountId, campaignId],
        queryFn: ({ signal }) => Request<SocialCapacity>({
            method: "GET",
            url: `/social/accounts/${encodeURIComponent(accountId)}/capacity`,
            params: campaignId ? { campaign_id: campaignId } : undefined,
            authorization: true,
            preserveJson: true,
            signal,
        }),
        refetchInterval: 60_000,
        retry: false,
    });
    if (q.isPending) return (
        <p role="status" className="flex items-center gap-1 text-[12px] text-slate-500">
            <Loader2Icon className="size-3 animate-spin" /> Checking social capacity…
        </p>
    );
    if (q.isError) return (
        <p role="status" className="text-[12px] text-slate-500">
            Social forecast unavailable. <button type="button" className="font-medium text-sky-700 hover:underline" onClick={() => void q.refetch()}>Try again</button>
        </p>
    );
    const data = q.data;
    const actions = data.actions ?? [];
    const campaigns = data.campaigns ?? [];
    const queue = data.queue ?? [];
    const clock = new Intl.DateTimeFormat(undefined, { timeZone: data.timezone, hour: "numeric", minute: "2-digit", month: "short", day: "numeric" });
    if (campaignId) {
        const mine = campaigns.filter((c) => c.campaignId === campaignId);
        const affected = campaigns.filter((c) => c.campaignId !== campaignId && c.previousExpectedToday !== c.expectedToday);
        return (
            <div className="space-y-1 text-[11.5px] tabular-nums text-slate-600">
                {data.status !== "active" && <p className="text-amber-800">Account {data.status.replaceAll("_", " ")}. Check it before launching.</p>}
                {!mine.length && <p>No eligible steps expected on this sender today.</p>}
                {mine.map((row) => (
                    <div key={row.action}>
                        <span className="font-medium text-slate-900">{actionPlural(row.action)} · {row.expectedToday} expected today</span>
                        {row.nextAt && <> · Next around {clock.format(new Date(row.nextAt))} ({data.timezone})</>}
                        {row.reason && <p>{row.reason}</p>}
                    </div>
                ))}
                {affected.map((row, i) => <p key={i}>{row.name} · {actionPlural(row.action)} from {row.previousExpectedToday} to {row.expectedToday}</p>)}
            </div>
        );
    }

    return (
        <div className="space-y-5 text-[12px] text-slate-600">
            <section>
                <h3 className="mb-2 font-medium text-slate-900">Today · {data.timezone}</h3>
                <div className="grid gap-3 sm:grid-cols-2">
                    {!actions.length && <p>No action limits available.</p>}
                    {actions.map((a) => (
                        <div key={a.type} className="space-y-1 tabular-nums">
                            <div className="flex justify-between gap-2">
                                <span>{actionPlural(a.type)}</span>
                                <span className="font-medium text-slate-900">{a.used} / {a.dailyLimit}</span>
                            </div>
                            <DitherMeter frac={a.dailyLimit ? Math.min(1, a.used / a.dailyLimit) : 0} height={5} />
                            <p className="text-[11px] text-slate-500">
                                {a.remaining} left today{a.weeklyLimit > 0 && <> · {a.weeklyUsed} / {a.weeklyLimit} in 7 days</>}
                            </p>
                        </div>
                    ))}
                </div>
            </section>
            <section>
                <h3 className="font-medium text-slate-900">Campaigns on this sender</h3>
                <p className="mt-1 mb-2">Due follow-ups go first. Estimates include actions already used. Limits, replies and pacing can change the queue.</p>
                {!campaigns.length && <p>No campaigns are using this sender today.</p>}
                {campaigns.map((row, i) => (
                    <div key={i} className="border-t border-slate-100 py-2 tabular-nums">
                        <div className="flex flex-wrap justify-between gap-x-2">
                            {row.campaignId === "other" ? <span>{row.name}</span> : (
                                <Link to="/app/campaigns/$id/preferences" params={{ id: row.campaignId }} hash="capacity"
                                    className="break-words font-medium text-sky-700 hover:underline">{row.name}</Link>
                            )}
                            <span>{row.used} used · <strong className="font-medium text-slate-900">{row.expectedToday} expected</strong></span>
                        </div>
                        <p>{actionPlural(row.action)}{row.campaignId !== "other" && <> · {allocationLabel({
                            priority: row.priority, allocation_mode: row.allocationMode, allocation_weight: row.allocationWeight, reserved_slots: row.reservedSlots,
                        })}</>}</p>
                        {row.nextAt && <p>Next around {clock.format(new Date(row.nextAt))}</p>}
                        {row.reason && <p className="mt-0.5 text-[11.5px]">{row.reason}</p>}
                    </div>
                ))}
            </section>
            <section>
                <h3 className="mb-1 font-medium text-slate-900">Upcoming actions</h3>
                {!queue.length && <p>No upcoming actions scheduled.</p>}
                <ol className="divide-y divide-slate-100">
                    {queue.map((item, i) => (
                        <li key={i} className="flex flex-wrap items-baseline gap-x-2 py-2">
                            <time dateTime={item.at} className="tabular-nums text-slate-800">{clock.format(new Date(item.at))}</time>
                            {item.followUp && <span className="font-medium text-sky-700">Follow-up</span>}
                            <span>{actionLabel(item.action)}</span>
                            <span className="ml-auto break-words">{item.name}</span>
                        </li>
                    ))}
                </ol>
            </section>
        </div>
    );
}
