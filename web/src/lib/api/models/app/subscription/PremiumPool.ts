// The Premium pool: the paid warmup tier above the Regular pool every paid plan includes.

export interface PremiumPoolSizeOffer {
    /** Send this value back as size, including for Unlimited. */
    mailboxes: number;
    unlimited: boolean;
    monthly_cents: number;
    yearly_cents: number;
    /** What this workspace pays per interval after any plan discount. */
    charge_cents: number;
    business_discount: boolean;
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
    /** Use unlimited to decide whether to display a count. */
    effective: number;
    unlimited: boolean;
    /** Recurring add-on price for this plan, even for a retired size. */
    current_charge_cents: number;
    admitted: number;
    qualifying: number;
    yearly: boolean;
    /** Zero for Unlimited. */
    share_cap: number;
    sizes: PremiumPoolSizeOffer[];
    swept_at?: string;
}

export interface PremiumPoolPreview {
    amount_due_cents: number;
    proration_cents: number;
    currency: string;
    next_billing_date: string;
}

export type PremiumPoolPreference = "auto" | "prefer" | "never";
