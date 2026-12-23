import { plural } from './report';

/** The same planning rules as the "how many mailboxes" post. */
export const planning = { buffer: 1.25, perDomain: 3, warmupStart: 10, warmupStep: 1, warmupCeiling: 40, workingDays: 21, weeksMin: 3, weeksMax: 6 };

export const plannerDefaults = { contacts: 3000, steps: 3, cap: 40, perDomain: planning.perDomain };
export type PlannerInput = typeof plannerDefaults;

export function plan({ contacts, steps, cap, perDomain }: PlannerInput) {
  const emails = contacts * steps;
  const daily = Math.ceil(emails / planning.workingDays);
  const active = Math.ceil(daily / cap);
  const mailboxes = Math.ceil((daily / cap) * planning.buffer);
  const domains = Math.ceil(mailboxes / perDomain);
  const n = (value: number) => value.toLocaleString('en-US');
  return {
    mailboxes: n(mailboxes),
    domains: n(domains),
    daily: n(daily),
    monthly: n(emails),
    active: plural(active, 'mailbox', 'mailboxes'),
    spare: plural(mailboxes - active, 'mailbox', 'mailboxes'),
    // A lost domain takes its mailboxes with it.
    atRisk: `${Math.round((Math.min(perDomain, mailboxes) / mailboxes) * 100)}% of your sending`,
  };
}

/** Date for a mailbox that starts warming today, in whole weeks. */
export const weeksFrom = (start: Date, weeks: number) => new Date(start.getFullYear(), start.getMonth(), start.getDate() + weeks * 7);
