import {
    Bot,
    CircleHelp,
    Handshake,
    Link2,
    Mail,
    Megaphone,
    MessagesSquare,
    Search,
    UserRoundPlus,
    type LucideIcon,
} from "lucide-react";
import type { AcquisitionSource, SignupChannel } from "@/lib/api/client/admin/analytics";

export const CHANNELS: Record<SignupChannel, { label: string; icon: LucideIcon; hint: string }> = {
    search: { label: "Search", icon: Search, hint: "Unpaid search results" },
    ads: { label: "Paid ads", icon: Megaphone, hint: "Links tagged as paid, such as utm_medium=cpc" },
    ai: { label: "AI assistants", icon: Bot, hint: "ChatGPT, Claude and the like, and sign-ups an AI agent made" },
    social: { label: "Social", icon: MessagesSquare, hint: "X, Reddit, LinkedIn, YouTube and similar" },
    email: { label: "Email", icon: Mail, hint: "Newsletters and links opened in webmail" },
    referral: { label: "Other websites", icon: Link2, hint: "Directories, blogs and any other site that links here" },
    partner: { label: "Partners and referrals", icon: Handshake, hint: "Friends and colleagues, partner links, customer referrals and workspaces an agency or platform opened" },
    existing: { label: "Existing users", icon: UserRoundPlus, hint: "Another workspace by someone who already had an account" },
    unknown: { label: "Direct or unknown", icon: CircleHelp, hint: "No link, referrer or answer told us where they came from" },
};

export const CHANNEL_FILTER = "channel:";

// A newer backend may name a channel this build does not know.
export function channelInfo(channel: SignupChannel) {
    return CHANNELS[channel] ?? CHANNELS.unknown;
}

// One row per channel, summed from its sources, in the same shape.
export function byChannel(sources: AcquisitionSource[]): AcquisitionSource[] {
    const out = new Map<SignupChannel, AcquisitionSource>();
    for (const s of sources) {
        const row = out.get(s.channel);
        if (!row) {
            out.set(s.channel, { ...s, key: CHANNEL_FILTER + s.channel, label: channelInfo(s.channel).label });
            continue;
        }
        for (const k of ["signups", "answered", "connected", "sent", "converted", "new_customers", "new_mrr_cents", "customers", "mrr_cents"] as const) {
            row[k] += s[k];
        }
    }
    return [...out.values()];
}

export function filterLabel(filter: string, sources: AcquisitionSource[]): string {
    if (filter.startsWith(CHANNEL_FILTER)) return channelInfo(filter.slice(CHANNEL_FILTER.length) as SignupChannel).label;
    return sources.find((s) => s.key === filter)?.label ?? filter;
}
