import {
    BriefcaseIcon,
    ChartColumnIcon,
    InboxIcon,
    MailIcon,
    MessageCircleIcon,
    PlugIcon,
    SendIcon,
    ShoppingBagIcon,
    UsersIcon,
    type LucideIcon,
} from "lucide-react";

export interface ScopeArea {
    key: string;
    title: string;
    icon: LucideIcon;
    // What the scopes allow in this area, in the order the area lists them.
    abilities: { label: string; sensitive: boolean }[];
}

interface AreaDef {
    key: string;
    title: string;
    icon: LucideIcon;
    scopes: Record<string, string>;
    sensitive?: string[];
}

const AREAS: AreaDef[] = [
    {
        key: "campaigns",
        title: "Campaigns",
        icon: SendIcon,
        scopes: { read_campaigns: "View", write_campaigns: "Create and edit", bulk_campaigns: "Bulk actions" },
    },
    {
        key: "contacts",
        title: "Contacts",
        icon: UsersIcon,
        scopes: {
            read_contacts: "View",
            write_contacts: "Add and edit",
            bulk_contacts: "Bulk import and delete",
            ai_research: "AI research",
        },
    },
    {
        key: "inbox",
        title: "Inbox",
        icon: InboxIcon,
        scopes: { read_unibox: "Read", write_unibox: "Reply", read_templates: "View templates", write_templates: "Edit templates" },
    },
    {
        key: "mailboxes",
        title: "Mailboxes",
        icon: MailIcon,
        scopes: { read_emails: "View", write_emails: "Change settings", connect_emails: "Connect" },
    },
    { key: "crm", title: "CRM", icon: BriefcaseIcon, scopes: { read_crm: "View", write_crm: "Edit" } },
    {
        key: "social",
        title: "Social",
        icon: MessageCircleIcon,
        scopes: { read_social: "View", manage_social: "Manage and reply" },
    },
    {
        key: "analytics",
        title: "Analytics and logs",
        icon: ChartColumnIcon,
        scopes: { read_analytics: "Analytics", manage_reports: "Client reports", read_audit_logs: "Audit log" },
    },
    {
        key: "store",
        title: "Store",
        icon: ShoppingBagIcon,
        scopes: { read_store: "View", manage_store: "Buy and cancel" },
        sensitive: ["manage_store"],
    },
    {
        key: "tools",
        title: "Tools and integrations",
        icon: PlugIcon,
        scopes: {
            ai_agent: "AI assistant",
            integrations: "Integrations",
            webhooks: "Webhooks",
            realtime_subscribe: "Live updates",
            warmup_routing: "Warmup routing",
            import_tools: "Imports",
            api_keys: "API keys",
        },
    },
];

function humanize(scope: string): string {
    const s = scope.replace(/_/g, " ");
    return s.charAt(0).toUpperCase() + s.slice(1);
}

// groupScopes folds OAuth scope strings into product areas a person recognises; unknown scopes land in "Other".
export function groupScopes(scopes: string[]): ScopeArea[] {
    const have = new Set(scopes);
    const placed = new Set<string>();
    const out: ScopeArea[] = [];
    for (const a of AREAS) {
        const abilities: ScopeArea["abilities"] = [];
        for (const [scope, label] of Object.entries(a.scopes)) {
            if (!have.has(scope)) continue;
            // A sensitive ability spends the workspace's money.
            abilities.push({ label, sensitive: a.sensitive?.includes(scope) ?? false });
            placed.add(scope);
        }
        if (abilities.length > 0) out.push({ key: a.key, title: a.title, icon: a.icon, abilities });
    }
    const rest = scopes.filter((s) => !placed.has(s));
    if (rest.length > 0) out.push({ key: "other", title: "Other", icon: PlugIcon, abilities: rest.map((r) => ({ label: humanize(r), sensitive: false })) });
    return out;
}
