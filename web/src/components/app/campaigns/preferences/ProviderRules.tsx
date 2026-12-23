// The provider rule editor: one row per recipient provider that gets its own
// treatment. A single provider's rule replaces its family's.

import { PlusIcon, Trash2Icon } from "lucide-react";
import type { EspRule, EspRuleAction, EspRules } from "@/lib/api/models/app/campaigns/Campaign";
import type Inbox from "@/lib/api/models/app/emails/Inbox";
import { NumberInput } from "@/components/ui/field";
import { PopoverMenu, PopoverMenuContent, PopoverMenuItem, PopoverMenuTrigger } from "@/components/ui/popover-menu";
import SelectMenu from "@/components/ui/select-menu";
import ProviderLogo from "@/components/app/emails/ProviderLogo";
import { ESP_ACTIONS, ESP_FAMILIES, ESP_HOSTS, espFamily, espProviderLabel, espRuleError, espRuleKeys, isEspFamily, selectsSenders, skipsEveryone } from "@/lib/espRules";
import RuleSenderPicker from "./RuleSenderPicker";
import { SettingRow } from "./components/CampaignPreferenceBoolBox";

const DAILY_LIMIT_MAX = 5000;

const FAMILY_HINT: Record<string, string> = {
    google: "Google Workspace and Gmail",
    microsoft: "Microsoft 365 and Outlook.com",
    other: "Everyone not on Google or Microsoft",
};

export default function ProviderRules({
    rules,
    onChange,
    pool,
    allMailboxes,
    loading,
}: {
    rules: EspRules;
    onChange: (next: EspRules) => void;
    pool: Inbox[];
    allMailboxes: Inbox[];
    loading: boolean;
}) {
    const keys = espRuleKeys(rules);
    const patch = (key: string, p: Partial<EspRule>) => onChange({ ...rules, [key]: { ...rules[key], ...p } });
    const setAction = (key: string, action: EspRuleAction) =>
        onChange({
            ...rules,
            [key]: {
                action,
                ...(selectsSenders(action) && { senders: rules[key].senders, mailboxes: rules[key].mailboxes }),
                ...(action !== "skip" && { daily_limit: rules[key].daily_limit }),
            },
        });
    const add = (key: string) => {
        const next: EspRules = { ...rules, [key]: { action: "skip" } };
        onChange(skipsEveryone(next) ? { ...rules, [key]: { action: "default" } } : next);
    };
    const remove = (key: string) => onChange(Object.fromEntries(Object.entries(rules).filter(([k]) => k !== key)));

    return (
        <SettingRow
            title="Provider rules"
            description="Treat leads on one email provider differently: skip them, choose who may write to them, or cap how many go out a day. Leads without a rule follow provider matching above."
            stack
            control={
                <div className="space-y-2">
                    {keys.map((key) => (
                        <RuleRow
                            key={key}
                            id={key}
                            rule={rules[key]}
                            overridden={isEspFamily(key) ? keys.filter((k) => !isEspFamily(k) && espFamily(k) === key) : []}
                            pool={pool}
                            allMailboxes={allMailboxes}
                            loading={loading}
                            onAction={(a) => setAction(key, a)}
                            onPatch={(p) => patch(key, p)}
                            onRemove={() => remove(key)}
                        />
                    ))}
                    {skipsEveryone(rules) && (
                        <p className="text-[11px] text-rose-600">These rules skip everyone, so the campaign would email nobody. Leave at least one provider.</p>
                    )}
                    <AddRule taken={keys} onAdd={add} />
                </div>
            }
        />
    );
}

function RuleRow({
    id,
    rule,
    overridden,
    pool,
    allMailboxes,
    loading,
    onAction,
    onPatch,
    onRemove,
}: {
    id: string;
    rule: EspRule;
    overridden: string[];
    pool: Inbox[];
    allMailboxes: Inbox[];
    loading: boolean;
    onAction: (a: EspRuleAction) => void;
    onPatch: (p: Partial<EspRule>) => void;
    onRemove: () => void;
}) {
    const name = espProviderLabel(id);
    const error = espRuleError(rule);
    const limit = rule.daily_limit ?? 0;
    const hint = overridden.length > 0 ? `Except ${overridden.map(espProviderLabel).join(", ")}, with its own rule` : FAMILY_HINT[id];
    return (
        <div role="group" aria-label={`Rule for ${name}`} className="space-y-2.5 rounded-lg border border-slate-200 bg-white p-3">
            <div className="flex items-center gap-2.5">
                <ProviderLogo id={id} size="lg" />
                <div className="min-w-0 flex-1">
                    <p className="truncate text-[12.5px] font-medium text-slate-900">{name}</p>
                    {hint && <p className="truncate text-[11px] text-slate-500">{hint}</p>}
                </div>
                <div className="hidden sm:block">
                    <SelectMenu aria-label={`What to do with ${name} leads`} value={rule.action} onChange={(v) => onAction(v as EspRuleAction)} options={ESP_ACTIONS} align="end" className="w-52" />
                </div>
                <button
                    type="button"
                    onClick={onRemove}
                    aria-label={`Remove the rule for ${name}`}
                    className="inline-flex size-7 shrink-0 items-center justify-center rounded-md text-slate-400 transition-colors hover:bg-slate-100 hover:text-rose-600"
                >
                    <Trash2Icon className="h-3.5 w-3.5" />
                </button>
            </div>
            <div className="sm:hidden">
                <SelectMenu aria-label={`What to do with ${name} leads`} value={rule.action} onChange={(v) => onAction(v as EspRuleAction)} options={ESP_ACTIONS} fullWidth />
            </div>
            {selectsSenders(rule.action) && (
                <div className="space-y-1">
                    <RuleSenderPicker
                        label={`Senders for ${name}`}
                        senders={rule.senders ?? []}
                        mailboxes={rule.mailboxes ?? []}
                        pool={pool}
                        allMailboxes={allMailboxes}
                        loading={loading}
                        onChange={onPatch}
                    />
                    {error && <p className="text-[11px] text-amber-700">{error}</p>}
                </div>
            )}
            {rule.action === "skip" ? (
                <p className="text-[11px] text-slate-500">No emails go to these leads, and leads already in the sequence get no further steps.</p>
            ) : (
                <div className="flex flex-wrap items-center gap-2">
                    <label htmlFor={`esp-limit-${id}`} className="text-[11.5px] text-slate-600">Daily limit</label>
                    <NumberInput
                        id={`esp-limit-${id}`}
                        value={limit}
                        min={0}
                        max={DAILY_LIMIT_MAX}
                        onChange={(v) => onPatch({ daily_limit: v })}
                        suffix={limit === 0 ? "= no limit" : "emails / day"}
                        className="w-44"
                    />
                </div>
            )}
        </div>
    );
}

function AddRule({ taken, onAdd }: { taken: string[]; onAdd: (key: string) => void }) {
    const groups = [
        { label: "Everyone on", items: ESP_FAMILIES.filter((k) => !taken.includes(k)) as string[] },
        { label: "One provider", items: ESP_HOSTS.filter((k) => !taken.includes(k)) },
    ].filter((g) => g.items.length > 0);
    if (groups.length === 0) return null;
    return (
        <PopoverMenu>
            <PopoverMenuTrigger asChild>
                <button
                    type="button"
                    className="inline-flex h-7 items-center gap-1.5 rounded-md border border-dashed border-slate-300 px-2.5 text-[12px] font-medium text-slate-500 transition-colors hover:border-slate-400 hover:text-slate-700"
                >
                    <PlusIcon className="h-3 w-3" />
                    Add a provider rule
                </button>
            </PopoverMenuTrigger>
            <PopoverMenuContent minWidth={220} className="max-h-72 overflow-y-auto">
                {groups.map((g) => (
                    <div key={g.label}>
                        <div className="px-2 pb-0.5 pt-1.5 text-[10px] font-medium uppercase tracking-[0.14em] text-slate-400">{g.label}</div>
                        {g.items.map((k) => (
                            <PopoverMenuItem key={k} onSelect={() => onAdd(k)} icon={<ProviderLogo id={k} size="xs" framed={false} />}>
                                {espProviderLabel(k)}
                            </PopoverMenuItem>
                        ))}
                    </div>
                ))}
            </PopoverMenuContent>
        </PopoverMenu>
    );
}
