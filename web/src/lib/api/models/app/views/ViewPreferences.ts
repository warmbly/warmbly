import type { MailboxImportSettings } from "../emails/MailboxImport";

// The lists that save columns and a sort.
export type ColumnViewName = "contacts" | "campaign_leads";
export type ViewName = ColumnViewName | "unibox_rail" | "mailbox_import" | "mailbox_warmup_days";

export type MailboxImportPreferences = Pick<MailboxImportSettings,
    "warmup" | "warmup_start" | "warmup_max" | "warmup_increase" | "warmup_reply_rate">;

type ViewLayout<V extends ViewName> = V extends "mailbox_import" ? MailboxImportPreferences :
    V extends "mailbox_warmup_days" ? Pick<MailboxImportSettings, "warmup_days"> :
    V extends "unibox_rail" ? UniboxRailLayout : never;

// The unibox scope rail's arrangement, the layout of the unibox_rail view.
// Mirrors models.UniboxRailLayout; keys are the rail's scope keys.
export interface UniboxRailLayout {
    favorites: { key: string; name?: string }[];
    hidden: string[];
    order: Record<string, string[]>;
    section_order: string[];
}

export interface ViewSort {
    by: string;
    reverse: boolean;
}

export interface ViewPreferences<V extends ViewName = ViewName> {
    view: V;
    // Column ids in display order. Empty means the list's default layout.
    columns: string[];
    // Null or absent means the list's default sort.
    sort?: ViewSort | null;
    layout?: Partial<ViewLayout<V>> | null;
    updated_at?: Date | null;
}

export interface ViewPreferencesEnvelope<V extends ViewName = ViewName> {
    preferences: ViewPreferences<V>;
}

// A partial write: a field left out keeps its saved value. `columns: []` is
// the default layout; `sort: { by: "" }` the default sort.
export interface UpdateViewPreferences<V extends ViewName = ViewName> {
    columns?: string[];
    sort?: ViewSort;
    layout?: ViewLayout<V> | null;
}
