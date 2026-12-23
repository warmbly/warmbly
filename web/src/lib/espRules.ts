// Campaign provider rules as the scheduler reads them (internal/models/campaign_esp_rules.go,
// internal/scheduler/provider_policy.go). The server validates; this mirrors it so the form can explain.
import type { EspRule, EspRuleAction, EspRules } from "@/lib/api/models/app/campaigns/Campaign";
import { MAIL_HOST_LABELS, isPersonalGmail, mailHostLogo } from "@/lib/mailHost";

export const ESP_FAMILIES = ["google", "microsoft", "other"] as const;
export type EspFamily = (typeof ESP_FAMILIES)[number];

/** The concrete providers a rule can name beside the families. */
export const ESP_HOSTS = Object.keys(MAIL_HOST_LABELS).filter((h) => h !== "other");

const FAMILY_LABELS: Record<EspFamily, string> = { google: "Google", microsoft: "Microsoft", other: "Other providers" };

export function espProviderLabel(key: string): string {
    return FAMILY_LABELS[key as EspFamily] ?? MAIL_HOST_LABELS[key as keyof typeof MAIL_HOST_LABELS] ?? key;
}

export function espFamily(host: string): EspFamily {
    return mailHostLogo(host) ?? "other";
}

export function isEspFamily(key: string): key is EspFamily {
    return (ESP_FAMILIES as readonly string[]).includes(key);
}

export const ESP_ACTIONS: { value: EspRuleAction; label: string }[] = [
    { value: "default", label: "Follow provider matching" },
    { value: "any", label: "Send from any mailbox" },
    { value: "prefer", label: "Prefer these senders" },
    { value: "only", label: "Only these senders" },
    { value: "never", label: "Never these senders" },
    { value: "skip", label: "Skip these leads" },
];

export function selectsSenders(action: EspRuleAction): boolean {
    return action === "prefer" || action === "only" || action === "never";
}

type Mailbox = { id: string; email: string; provider: string; mail_host?: string };

// The free consumer domains, as mailhost.known reads them.
const CONSUMER_DOMAINS: [RegExp, string][] = [
    [/^(gmail|googlemail)\.com$/, "gmail"],
    [/^((msn|passport|windowslive)\.com|(hotmail|live|outlook)(\.[a-z]{2,3}){1,2})$/, "outlook"],
    [/^((ymail|rocketmail)\.com|yahoo(?!\.co\.jp$)(\.[a-z]{2,3}){1,2})$/, "yahoo"],
    [/^(aol|aim)\.com$/, "aol"],
    [/^(icloud|me|mac)\.com$/, "icloud"],
    [/^(zoho\.(com|eu)|zohomail\.(com|eu|in))$/, "zoho"],
    [/^(ya\.ru|yandex(\.[a-z]{2,3}){1,2})$/, "yandex"],
    [/^(proton\.me|protonmail\.(com|ch)|pm\.me)$/, "proton"],
    [/^fastmail\.(com|fm)$/, "fastmail"],
    [/^gmx(\.[a-z]{2,3}){1,2}$/, "gmx"],
];

function consumerHost(address: string): string {
    const domain = address.slice(address.lastIndexOf("@") + 1).trim().toLowerCase();
    return CONSUMER_DOMAINS.find(([re]) => re.test(domain))?.[1] ?? "";
}

/** Who hosts a mailbox (mailhost.ForMailbox): the detected host, else read from how it connects and its address. */
export function mailboxHost(m: Mailbox): string {
    if (m.mail_host === "gmail" || m.mail_host === "google_workspace" || (!m.mail_host && m.provider === "gmail"))
        return isPersonalGmail(m.email) ? "gmail" : "google_workspace";
    const known = consumerHost(m.email);
    if (m.mail_host === "microsoft365" || (!m.mail_host && m.provider === "outlook")) return known === "outlook" ? "outlook" : "microsoft365";
    return m.mail_host || known;
}

/** Whether a rule names this mailbox, by id or by its provider. */
export function ruleSelects(rule: EspRule, m: Mailbox): boolean {
    if (rule.mailboxes?.includes(m.id)) return true;
    const host = mailboxHost(m);
    return !!rule.senders?.some((s) => s === espFamily(host) || (host !== "" && s === host));
}

/** Rules in display order: families first, then single providers. */
export function espRuleKeys(rules: EspRules): string[] {
    const order: string[] = [...ESP_FAMILIES, ...ESP_HOSTS];
    return Object.keys(rules).sort((a, b) => order.indexOf(a) - order.indexOf(b));
}

function canonical(rules: EspRules | undefined): string {
    const r = rules ?? {};
    return JSON.stringify(
        espRuleKeys(r).map((k) => [k, r[k].action, [...(r[k].senders ?? [])].sort(), [...(r[k].mailboxes ?? [])].sort(), r[k].daily_limit || 0]),
    );
}

export function sameEspRules(a: EspRules | undefined, b: EspRules | undefined): boolean {
    return canonical(a) === canonical(b);
}

export const DAILY_LIMIT_MAX = 5000;

export function espRuleError(rule: EspRule): string | null {
    const limit = rule.daily_limit ?? 0;
    if (!Number.isInteger(limit) || limit < 0 || limit > DAILY_LIMIT_MAX) return `Daily limit must be a whole number from 0 to ${DAILY_LIMIT_MAX}.`;
    if (selectsSenders(rule.action) && !rule.senders?.length && !rule.mailboxes?.length) return "Pick at least one provider or mailbox.";
    return null;
}

export function skipsEveryone(rules: EspRules): boolean {
    return [...ESP_HOSTS, "other"].every((h) => (rules[h] ?? rules[espFamily(h)])?.action === "skip");
}

export function espRulesError(rules: EspRules | undefined): string | null {
    if (!rules) return null;
    for (const key of espRuleKeys(rules)) {
        const err = espRuleError(rules[key]);
        if (err) return `Provider rule for ${espProviderLabel(key)}: ${err}`;
    }
    return skipsEveryone(rules) ? "The provider rules skip everyone, so the campaign would email nobody. Leave at least one provider." : null;
}
