import {
    KeyRoundIcon,
    MailMinusIcon,
    BotIcon,
    NetworkIcon,
    ShoppingCartIcon,
    ChartColumnIcon,
    MailboxIcon,
    MegaphoneIcon,
    SendIcon,
    UsersRoundIcon,
    WebhookIcon,
} from "lucide-react";
import { PermissionList, RequestedAccessHeading, WithheldPermissions, type Permission } from "@/components/consent/Permissions";
import { Checkbox } from "@/components/ui/checkbox";
import type { OAuthConsentInfo } from "@/lib/api/models/app/oauth/OAuthApp";
import { cn } from "@/lib/utils";

const GROUPS: Permission[] = [
    {
        scopes: ["read_contacts", "write_contacts", "bulk_contacts"],
        title: "Contacts",
        description: "View, add and edit contacts. Import, update, export and delete them in bulk.",
        icon: UsersRoundIcon,
    },
    {
        scopes: ["read_campaigns", "write_campaigns"],
        title: "Campaigns",
        description: "View, create, edit and delete campaigns and sequences.",
        icon: MegaphoneIcon,
    },
];

const WORKSPACE_GROUPS: Permission[] = [
    {
        scopes: ["read_social", "manage_social", "read_unibox", "write_unibox", "read_templates", "write_templates"],
        title: "Social accounts and conversations",
        description: "Use connected accounts, search for leads, send social messages and manage your inbox and templates.",
        icon: NetworkIcon,
    },
    {
        scopes: ["ai_agent", "ai_research", "integrations", "import_tools", "read_crm", "write_crm"],
        title: "Agents, integrations and CRM",
        description: "Use AI tools, run research, connect services, import data and manage deals and tasks.",
        icon: BotIcon,
    },
    {
        scopes: ["read_store", "manage_store", "warmup_routing"],
        title: "Purchases and warmup",
        description: "Buy and renew domains and mailboxes with your balance, edit DNS and manage warmup routing.",
        icon: ShoppingCartIcon,
    },
    {
        scopes: ["read_analytics", "read_audit_logs", "read_team", "manage_reports", "bulk_campaigns"],
        title: "Reports and workspace activity",
        description: "Manage reports and campaigns in bulk. View analytics, team members and audit logs.",
        icon: ChartColumnIcon,
    },
];

const SCOPE_NOTES: Record<string, string> = {
    graphkit: "Use your connected GraphKit tools as you. An agent can send, spend or delete without another approval.",
    connect_emails: "Add mailboxes to this workspace with their passwords or sign-ins, and import them in bulk. It can never read a password back.",
    bulk_contacts: "Import, update, export and remove contacts in bulk.",
    webhooks: "Manage endpoints for event notifications.",
};

function permissionRows(scopes: string[], graphKit: boolean, workspace: boolean) {
    // A summary only applies when the member can grant every scope it describes.
    const remaining = new Set(scopes);
    const groups = workspace ? [...GROUPS, ...WORKSPACE_GROUPS] : GROUPS;
    const rows = groups.filter((group) => group.scopes.every((s) => remaining.has(s)));
    for (const group of rows) {
        for (const scope of group.scopes) remaining.delete(scope);
    }
    if (graphKit && remaining.has("read_emails") && remaining.has("write_emails")) {
        remaining.delete("read_emails");
        remaining.delete("write_emails");
        rows.push({
            scopes: ["read_emails", "write_emails"],
            title: "Mailboxes",
            description: "GraphKit and its connected AI tools can view all mailboxes, edit limits and schedules, control warmup, import from linked vendors and disconnect mailboxes.",
            icon: MailboxIcon,
        });
    }
    if (graphKit && remaining.delete("webhooks")) {
        rows.push({
            scopes: ["webhooks"],
            title: "Campaign events",
            description: "Receive replies, bounces and unsubscribes through this connection’s webhook.",
            icon: WebhookIcon,
        });
    }
    for (const scope of remaining) {
        rows.push({
            scopes: [scope],
            title: scope.replaceAll("_", " "),
            description: SCOPE_NOTES[scope],
            icon: scope === "webhooks" ? WebhookIcon : KeyRoundIcon,
        });
    }
    return rows;
}

interface AccessProps {
    info: OAuthConsentInfo;
    graphKit: boolean;
    launch: boolean;
    onLaunchChange: (enabled: boolean) => void;
    submitting: boolean;
}

export default function RequestedAccess({ info, graphKit, launch, onLaunchChange, submitting }: AccessProps) {
    const workspace = graphKit && info.client_id === "wmcid_graphkit_workspace";
    const rows = permissionRows(info.scopes, graphKit, workspace);
    const launchOption = info.launch_campaigns;
    const count = info.scopes.length + info.withheld_scopes.length + (launchOption ? 1 : 0);
    const noun = count === 1 ? "permission" : "permissions";
    const launchDescription = launchOption?.allowed
        ? "Includes campaign launches. With workspace permission, this app can also run placement tests and send real email from your mailboxes. You can withdraw access later."
        : "Your role in this workspace cannot launch campaigns, so this app cannot either.";

    return (
        <section aria-labelledby="requested-access">
            <RequestedAccessHeading
                count={count}
                footer={
                    <>
                        {workspace ? "Sending email and launching campaigns are optional. " : info.requires_all_scopes && <><bdi>{info.name}</bdi> needs all {count} {noun}. </>}
                        You can revoke access in Settings → Security → Authorized apps.
                    </>
                }
            >
                <PermissionList rows={rows} detailed />
                {launchOption && (
                    <PermissionList detailed rows={[{
                        title: "Launch campaigns and allow sending",
                        description: launch ? "Included. The app can start and pause campaigns and send email from your mailboxes." : "Not included in this approval.",
                        scopes: ["send_campaigns"],
                        icon: SendIcon,
                    }]} />
                )}
                <WithheldPermissions scopes={info.withheld_scopes} detailed />
            </RequestedAccessHeading>

            {workspace && (
                <div className="mt-2 rounded-lg bg-sky-50 px-3.5 py-3 text-[13px] leading-relaxed text-sky-950">
                    <p className="font-semibold">Connect both workspaces</p>
                    <p className="mt-1">Agents can act as you in either workspace without asking again, including purchases, messages and deletions. Your existing providers stay connected. New non-admin mailboxes import automatically unless you turn that off.</p>
                </div>
            )}
            <PermissionList rows={rows} />
            {graphKit && !workspace && (
                <div className="flex items-start gap-3 border-t border-slate-200 pt-4 text-[13px] leading-normal text-pretty text-slate-600 sm:gap-3.5">
                    <MailMinusIcon aria-hidden className="mt-px h-[17px] w-[19px] shrink-0" strokeWidth={1.75} />
                    <p>{info.client_id === "wmcid_graphkit_mailboxes"
                        ? "Warmup sends email. This access doesn’t let GraphKit launch campaigns."
                        : "GraphKit can’t send email or launch campaigns."}</p>
                </div>
            )}
            {launchOption && (
                <label className={cn(
                    "mt-3 flex items-start gap-3 rounded-lg border border-slate-200 px-3 py-3",
                    launchOption.allowed && !submitting ? "cursor-pointer hover:bg-slate-50" : "cursor-not-allowed",
                )}>
                    <Checkbox
                        tone="slate"
                        className="mt-0.5"
                        checked={launch}
                        disabled={!launchOption.allowed || submitting}
                        onChange={(e) => onLaunchChange(e.target.checked)}
                    />
                    <span className="min-w-0">
                        <span className="block text-sm font-semibold text-slate-800">{workspace ? "Send email and launch campaigns" : "Launch campaigns and allow sending"}</span>
                        <span className="mt-1 block text-[13px] leading-normal text-slate-600">{workspace && launchOption.allowed ? "Includes replies, new messages and placement tests. Warmup can send email even with this option off. You can withdraw access later." : launchDescription}</span>
                    </span>
                </label>
            )}
            <WithheldPermissions scopes={info.withheld_scopes} />
        </section>
    );
}
