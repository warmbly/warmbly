// The Premium pool: the paid warmup tier above the Regular pool every paid plan includes.

export interface PremiumPoolSizeOffer {
    mailboxes: number;
    monthly_cents: number;
    yearly_cents: number;
    /** What this workspace pays per its interval after its plan's included size; 0 for included sizes. */
    charge_cents: number;
    included: boolean;
}

export default interface PremiumPoolStatus {
    /** False when the tier is off on this instance. */
    available: boolean;
    /** False when the size cannot be changed here; reason says why. */
    purchasable: boolean;
    reason?: string;
    size: number;
    included: number;
    /** Slots the workspace holds: the larger of size and included. */
    effective: number;
    admitted: number;
    qualifying: number;
    yearly: boolean;
    /** The most slots one workspace may hold at the tier's current size. */
    share_cap: number;
    sizes: PremiumPoolSizeOffer[];
    /** Size step above the last listed size. */
    block: number;
    block_cents: number;
    swept_at?: string;
}

export interface PremiumPoolPreview {
    amount_due_cents: number;
    proration_cents: number;
    currency: string;
    next_billing_date: string;
}

export type PremiumPoolPreference = "auto" | "prefer" | "never";
