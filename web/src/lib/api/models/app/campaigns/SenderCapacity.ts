export type SenderAllocation = {
    priority: "low" | "normal" | "high";
    allocation_mode: "smart" | "weighted" | "reserved";
    allocation_weight: number;
    reserved_slots: number;
};

export function senderAllocation(value: Partial<SenderAllocation> = {}): SenderAllocation {
    return {
        priority: value.priority || "normal",
        allocation_mode: value.allocation_mode || "smart",
        allocation_weight: value.allocation_weight ?? 0,
        reserved_slots: value.reserved_slots ?? 0,
    };
}

export function sameAllocation(a: Partial<SenderAllocation>, b: Partial<SenderAllocation>) {
    const left = senderAllocation(a);
    const right = senderAllocation(b);
    return left.priority === right.priority && left.allocation_mode === right.allocation_mode
        && left.allocation_weight === right.allocation_weight && left.reserved_slots === right.reserved_slots;
}

export function allocationLabel(value: Partial<SenderAllocation>) {
    const { allocation_mode: mode, allocation_weight: weight, reserved_slots: slots, priority } = senderAllocation(value);
    const label = mode === "weighted" ? "Weight " + (weight || { high: 20, normal: 10, low: 5 }[priority])
        : mode === "reserved" ? slots + " reserved" : "Smart";
    return label + " · " + priority + " priority";
}

export interface SenderCampaign extends SenderAllocation {
    campaign_id: string;
    name: string;
    sent_today: number;
    expected_today: number;
    previous_expected_today: number;
    remaining: number;
    follow_ups: number;
    reason: string;
    next_at?: string;
}

export interface SenderDay {
    account_id: string;
    email: string;
    daily_cap: number;
    sent_today: number;
    remaining: number;
    warmup_sent: number;
    reason: string;
    campaigns: SenderCampaign[] | null;
    queue: { campaign_id: string; name: string; action: "follow_up" | "new_lead"; at: string }[] | null;
}
