// Words the scopes a code asks for: at most a few rows on the card, every permission in the dialog behind it.

import { BotIcon, BriefcaseIcon, ChartColumnIcon, KeyRoundIcon, MailboxIcon, MegaphoneIcon, MessagesSquareIcon, SendIcon, UsersRoundIcon, type LucideIcon } from "lucide-react";
import type { Permission } from "@/components/consent/Permissions";

interface Group {
    title: string;
    icon: LucideIcon;
    /** Each scope on its own, for a combination no summary covers. */
    scopes: Record<string, string>;
    /** One sentence for exactly these scopes. */
    summaries: { scopes: string[]; text: string }[];
}

const GROUPS: Group[] = [
    {
        title: "Contacts and deals",
        icon: UsersRoundIcon,
        scopes: {
            read_contacts: "view contacts",
            write_contacts: "add and edit contacts",
            bulk_contacts: "import, export and delete contacts in bulk",
            read_crm: "view deals and tasks",
            write_crm: "manage deals and tasks",
            import_tools: "bring data over from another tool",
        },
        summaries: [
            { scopes: ["read_contacts", "write_contacts", "bulk_contacts", "read_crm", "write_crm", "import_tools"], text: "Manage contacts, deals and tasks. Import, export and delete in bulk." },
            { scopes: ["read_contacts", "read_crm"], text: "View contacts, deals and tasks." },
        ],
    },
    {
        title: "Campaigns and templates",
        icon: MegaphoneIcon,
        scopes: {
            read_campaigns: "view campaigns",
            write_campaigns: "create, edit and delete campaigns",
            bulk_campaigns: "change campaigns in bulk",
            read_templates: "view templates",
            write_templates: "edit templates",
        },
        summaries: [
            { scopes: ["read_campaigns", "write_campaigns", "bulk_campaigns", "read_templates", "write_templates"], text: "Create, edit and delete campaigns, sequences and templates." },
            { scopes: ["read_campaigns", "read_templates"], text: "View campaigns, sequences and templates." },
        ],
    },
    {
        title: "Mailboxes and domains",
        icon: MailboxIcon,
        scopes: {
            read_emails: "view mailboxes",
            write_emails: "change mailbox limits and warmup",
            connect_emails: "connect mailboxes",
            warmup_routing: "manage warmup routing",
            read_store: "view domains, orders and store prices",
            manage_store: "buy, renew and cancel domains and mailboxes with your balance",
        },
        summaries: [
            { scopes: ["read_emails", "write_emails", "connect_emails", "warmup_routing", "read_store", "manage_store"], text: "Connect mailboxes and change their limits and warmup. Buy, renew and cancel domains and mailboxes with your balance." },
            { scopes: ["read_emails", "write_emails", "connect_emails", "warmup_routing", "read_store"], text: "Connect mailboxes and change their limits and warmup. View your domains and orders." },
            { scopes: ["read_emails", "read_store"], text: "View mailboxes, domains and orders." },
        ],
    },
    {
        title: "Inbox and social",
        icon: MessagesSquareIcon,
        scopes: {
            read_unibox: "read your inbox",
            write_unibox: "send and reply to email",
            read_social: "read social conversations and search LinkedIn",
            manage_social: "reply on social and connect accounts, which can charge your balance",
        },
        summaries: [
            { scopes: ["read_unibox", "write_unibox", "read_social", "manage_social"], text: "Read, send and reply to email and social messages. Connect social accounts, which can charge your balance." },
            { scopes: ["read_unibox", "read_social"], text: "Read your inbox and social conversations, and search LinkedIn." },
        ],
    },
    {
        title: "AI and integrations",
        icon: BotIcon,
        scopes: {
            ai_agent: "use AI tools with your AI balance",
            ai_research: "research contacts with your AI balance",
            integrations: "manage connected services",
            webhooks: "manage webhooks",
            realtime_subscribe: "receive live events",
            graphkit: "use your GraphKit tools as you, which can send, spend or delete",
        },
        summaries: [
            { scopes: ["ai_agent", "ai_research", "integrations", "webhooks", "realtime_subscribe", "graphkit"], text: "Use your AI balance, connected services and webhooks. Use your GraphKit tools as you, which can send, spend or delete." },
            { scopes: ["ai_agent", "ai_research", "integrations", "webhooks", "realtime_subscribe"], text: "Use your AI balance, and manage connected services and webhooks." },
        ],
    },
    {
        title: "Reports and activity",
        icon: ChartColumnIcon,
        scopes: {
            read_analytics: "view analytics",
            manage_reports: "create and share reports",
            read_audit_logs: "view the audit log",
            read_team: "view your team",
        },
        summaries: [
            { scopes: ["read_analytics", "manage_reports", "read_audit_logs", "read_team"], text: "Create and share reports. View analytics, your team and the audit log." },
            { scopes: ["read_analytics", "read_audit_logs", "read_team"], text: "View analytics, your team and the audit log." },
        ],
    },
    {
        title: "Launch campaigns",
        icon: SendIcon,
        scopes: { send_campaigns: "start and stop campaigns, which sends real email from your mailboxes" },
        summaries: [],
    },
    {
        title: "Team and API keys",
        icon: KeyRoundIcon,
        scopes: { manage_team: "invite and remove members and change their roles", api_keys: "create and revoke API keys" },
        summaries: [],
    },
];

const REACHES_PEOPLE_OR_MONEY = ["send_campaigns", "write_unibox", "manage_store", "manage_social", "graphkit"];

function list(parts: string[]): string {
    return new Intl.ListFormat("en-GB", { type: "conjunction", style: "long" }).format(parts);
}

function sentence(parts: string[]): string {
    const joined = list(parts);
    return `${joined.charAt(0).toUpperCase()}${joined.slice(1)}.`;
}

const AREAS: [string, string[]][] = [
    ["contacts", ["read_contacts", "write_contacts", "bulk_contacts", "import_tools"]],
    ["deals", ["read_crm", "write_crm"]],
    ["campaigns", ["read_campaigns", "write_campaigns", "bulk_campaigns", "read_templates", "write_templates"]],
    ["mailboxes", ["read_emails", "write_emails", "connect_emails", "warmup_routing", "read_store"]],
    ["inbox", ["read_unibox", "read_social"]],
    ["reports", ["read_analytics", "manage_reports", "read_audit_logs", "read_team"]],
    ["integrations", ["integrations", "webhooks", "realtime_subscribe"]],
];

/** The card's rows: what it works on, what it does in your name or with your money, and who it can let in. */
export function accessSummary(scopes: string[]): Permission[] {
    const has = (...names: string[]) => names.filter((s) => scopes.includes(s));
    const rows: Permission[] = [];

    const areas = AREAS.filter(([, names]) => has(...names).length);
    const work = areas.flatMap(([, names]) => has(...names));
    if (work.length) {
        const viewing = work.every((s) => s.startsWith("read_"));
        rows.push({ scopes: work, title: viewing ? "View your workspace" : "Work in your workspace", icon: BriefcaseIcon, description: sentence(areas.map(([name]) => name)) });
    }

    const ai = has("ai_agent", "ai_research");
    const acts = has("send_campaigns", "write_unibox", "manage_social", "manage_store", "graphkit");
    if (acts.length) {
        const sends = has("send_campaigns", "write_unibox", "manage_social", "graphkit").length > 0;
        const spends = has("manage_store", "manage_social", "graphkit").length > 0;
        rows.push({
            scopes: [...acts, ...ai],
            title: sends && spends ? "Send and spend for you" : sends ? "Send for you" : "Spend your balance",
            icon: SendIcon,
            description: sentence([
                ...has("send_campaigns").map(() => "launch campaigns"),
                ...has("write_unibox").map(() => "send email"),
                ...has("manage_social").map(() => "message on social"),
                ...(has("manage_store", "manage_social").length ? ["buy with your balance"] : []),
                ...(ai.length ? ["use AI"] : []),
                ...has("graphkit").map(() => "act in GraphKit"),
            ]),
        });
    } else if (ai.length) {
        rows.push({ scopes: ai, title: "Use your AI balance", icon: BotIcon, description: "Run AI tools and contact research." });
    }

    const people = has("manage_team", "api_keys");
    if (people.length) {
        rows.push({
            scopes: people,
            title: people.length === 2 ? "Manage your team and API keys" : people[0] === "manage_team" ? "Manage your team" : "Manage API keys",
            icon: KeyRoundIcon,
            description: sentence([...has("manage_team").map(() => "invite and remove members"), ...has("api_keys").map(() => "create and revoke keys")]),
        });
    }

    const shown = rows.flatMap((row) => row.scopes);
    for (const scope of scopes.filter((s) => !shown.includes(s))) rows.push({ scopes: [scope], title: scope.replaceAll("_", " "), icon: KeyRoundIcon });
    return rows;
}

/** Every granted permission, grouped. */
export function accessRows(scopes: string[]): Permission[] {
    const left = new Set(scopes);
    const rows: Permission[] = [];
    for (const { title, icon, scopes: phrases, summaries } of GROUPS) {
        const held = Object.keys(phrases).filter((s) => left.delete(s));
        if (!held.length) continue;
        const summary = summaries.find((s) => s.scopes.length === held.length && s.scopes.every((x) => held.includes(x)));
        rows.push({ scopes: held, title, icon, description: summary?.text ?? sentence(held.map((s) => phrases[s])) });
    }
    for (const scope of left) rows.push({ scopes: [scope], title: scope.replaceAll("_", " "), icon: KeyRoundIcon });
    return rows;
}

/** Whether nothing here contacts anyone or spends the balance on a purchase. */
export function staysInside(scopes: string[]): boolean {
    return !scopes.some((s) => REACHES_PEOPLE_OR_MONEY.includes(s));
}

/** The sentence under the full access choice, naming what matters most in it. */
export function fullAccessText(scopes: string[]): string {
    const has = (...names: string[]) => names.some((s) => scopes.includes(s));
    const parts = [
        ...(has("send_campaigns") ? ["launch campaigns"] : []),
        ...(has("write_unibox", "manage_social") ? ["send messages"] : []),
        ...(has("manage_store", "manage_social") ? ["spend your balance"] : []),
        ...(has("graphkit") ? ["act in GraphKit"] : []),
        ...(has("manage_team") ? ["manage your team"] : []),
        ...(has("api_keys") ? ["create API keys"] : []),
    ];
    const everything = "Everything your role allows, without asking you again.";
    return parts.length ? `${everything} It can ${list(parts)}.` : everything;
}
