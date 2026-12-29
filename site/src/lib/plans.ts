// The plan catalogue the marketing site shows, in one place so the pricing page,
// its structured data and the markdown copies for agents cannot disagree.
// Prices and volumes mirror web/src/lib/plans.ts.

import { linkedInAccounts, linkedInIncluded, mailboxPrice, mailboxPriceLadder, mailboxRate, money, socialLine, socialPrice, socialPricing } from './addons';

// What a mailbox bought in the app costs a month on each plan tier.
const boxes = (n: number) => `Mailboxes bought in the app at ${mailboxRate(n)}`;
const socialRate = (n: number) => `${money(n)}/month each`;
const socialIncluded = (n: number) => `${n} included, ${money(socialPrice.standard)}/month per extra account`;

export interface PlanBenefit {
  icon: 'flame' | 'linkedin';
  label: string;
  anchor: string;
}

export const growBenefits: PlanBenefit[] = [
  { icon: 'linkedin', label: linkedInAccounts(linkedInIncluded.grow), anchor: '#social-accounts' },
];

export const businessBenefits: PlanBenefit[] = [
  { icon: 'flame', label: '250 Premium pool slots', anchor: '#premium-pool' },
  { icon: 'linkedin', label: linkedInAccounts(linkedInIncluded.business), anchor: '#social-accounts' },
];

export interface Plan {
  name: string;
  /** Monthly price in USD; null means priced on contract. */
  price: number | null;
  /** Per-month price billed yearly. */
  annual: number | null;
  perDay: number | null;
  sends: string;
  href: string;
  summary: string;
  featured?: boolean;
  included?: PlanBenefit[];
}

export const plans: Plan[] = [
  { name: 'Starter', price: 29, annual: 23, perDay: 150, sends: '150', href: 'https://app.warmbly.com/auth/register?plan=starter', summary: 'For small teams starting cold outreach.' },
  { name: 'Grow', price: 89, annual: 71, perDay: 3_000, sends: '3,000', href: 'https://app.warmbly.com/auth/register?plan=grow', summary: 'For teams sending from many mailboxes.', included: growBenefits },
  { name: 'Business', price: 329, annual: 263, perDay: 15_000, sends: '15,000', href: 'https://app.warmbly.com/auth/register?plan=business', summary: 'For established teams at real volume.', featured: true, included: businessBenefits },
  { name: 'Enterprise', price: null, annual: null, perDay: null, sends: '15,000+', href: '/contact/?topic=sales', summary: 'Custom volume, contract and support.' },
];

// Agency plans: one plan for every client workspace, sending from a shared monthly pool.
export const agencyPlans = [
  { name: 'Agency', price: 249, annual: 199, pool: 150_000, poolLabel: '150,000', href: 'https://app.warmbly.com/auth/register?plan=agency', summary: 'For agencies running outreach for a handful of clients or dozens.', features: ['Unlimited clients, no per-client fee', 'The CRM, the API and signed webhooks in every client workspace', 'Staff added to every client', 'Your logo, colour and portal domain on client pages', '$10 of shared AI each month', boxes(mailboxPrice.agency), socialLine(socialPrice.agency), 'Top-up packs: 50,000 sends for $85'] },
  { name: 'Agency Pro', price: 599, annual: 479, pool: 500_000, poolLabel: '500,000', href: 'https://app.warmbly.com/auth/register?plan=agency-pro', summary: 'For agencies that sell outreach under their own brand.', featured: true, features: ['Everything in Agency', 'Team roles and the audit log in every client workspace', 'No “Powered by Warmbly” on client pages', 'Sending kept apart from other customers', '1,000 Premium pool slots, shared across clients', '$30 of shared AI each month', boxes(mailboxPrice.agencyPro), socialLine(socialPrice.agencyPro), 'Top-up packs: 50,000 sends for $60'] },
  { name: 'Agency Scale', price: null, annual: null, pool: null, poolLabel: '1,000,000+', href: '/contact/?topic=sales', summary: 'For agencies sending at the largest volumes.', features: ['Everything in Agency Pro', 'Pool sized to your volume', 'Contract and support'] },
];

export const Y = '✓';
export const N = '–';
export const matrix: { group: string; rows: string[][] }[] = [
  {
    group: 'Sending',
    rows: [
      ['Cold emails a day', '150', '3,000', '15,000', '15,000+'],
      ['Mailboxes', 'Unlimited', 'Unlimited', 'Unlimited', 'Unlimited'],
      ['Contacts', 'Unlimited', 'Unlimited', 'Unlimited', 'Unlimited'],
      ['Mailboxes bought in the app', ...Array(4).fill(mailboxRate(mailboxPrice.standard))],
      ['Limit per mailbox', '50 a day, adjustable', '50 a day, adjustable', '50 a day, adjustable', '50 a day, adjustable'],
      ['A sign-in address no other customer uses', N, N, Y, Y],
    ],
  },
  {
    group: 'Deliverability',
    rows: [
      ['Regular warmup pool', 'Unlimited', 'Unlimited', 'Unlimited', 'Unlimited'],
      ['Premium pool slots', 'Add-on', 'Add-on', '250 included', 'Add-on'],
      ['Inbox placement tests', Y, Y, Y, Y],
      ['Suppression and one-click unsubscribe', Y, Y, Y, Y],
    ],
  },
  {
    group: 'Outreach',
    rows: [
      ['Sequences with branching', Y, Y, Y, Y],
      ['LinkedIn accounts', socialRate(socialPrice.standard), socialIncluded(linkedInIncluded.grow), socialIncluded(linkedInIncluded.business), socialRate(socialPrice.enterprise)],
      ['Unified inbox with reply labels', Y, Y, Y, Y],
      ['Automations', Y, Y, Y, Y],
    ],
  },
  {
    group: 'Team and platform',
    rows: [
      ['CRM with pipelines, deals and tasks', N, Y, Y, Y],
      ['API and signed webhooks', N, Y, Y, Y],
      ['Team roles and audit log', N, N, Y, Y],
      ['Single sign-on', N, N, N, Y],
      ['Support', 'Community', 'Email', 'Priority', 'Dedicated'],
    ],
  },
];

// Prices in USD, matching models.PremiumPoolSizes in internal/models/premium_pool.go.
export const premiumPoolSizes = [
  { mailboxes: 250, monthly: 149 },
  { mailboxes: 'Unlimited', monthly: 500 },
] as const;
export const premiumPoolYearlyMonths = 10;
export const usd = (n: number) => `$${n.toLocaleString('en-US')}`;

const [fixed, unlimited] = premiumPoolSizes;
const businessUnlimited = 350;
export const premiumPoolBusinessRate = `Business customers save ${usd(unlimited.monthly - businessUnlimited)} a month on Unlimited. Their discounted rate is ${usd(businessUnlimited)} a month or ${usd(businessUnlimited * premiumPoolYearlyMonths)} a year.`;
export const premiumPoolOptions = `Choose ${fixed.mailboxes} slots for ${usd(fixed.monthly)} a month or Unlimited for ${usd(unlimited.monthly)} a month. ${premiumPoolBusinessRate}`;
export const premiumPoolNote = 'Unlimited covers every qualifying mailbox in your workspace. Your plan’s fair use rules still apply. No warmup pool guarantees inbox placement.';

export const premiumPoolFacts: [string, string][] = [
  ['Who qualifies', 'A healthy Google or Microsoft mailbox with at least 30 days in a warmup pool and a 90% inbox rate across Google, Microsoft and Yahoo over at least 20 verified deliveries in the last 7 days. It keeps its slot until that rate drops below 85%.'],
  ['Filling slots', 'Every 15 minutes, Warmbly checks which mailboxes qualify. When slots are limited, mailboxes marked Prefer go first. Those marked Never stay in the Regular pool.'],
  ['Included', `Business includes ${fixed.mailboxes} slots. Agency Pro includes 1,000 slots shared across client workspaces.`],
  ['Billing', 'The add-on follows your plan’s billing cycle. Pay for ten months when billed yearly. We prorate increases right away and credit reductions on your next invoice.'],
];

export const pricingFaq: [string, string][] = [
  ['Do you charge per email sent?', 'No. Each plan includes a daily send budget. Unused volume doesn’t carry over to the next day.'],
  ['Is warmup charged separately?', 'Every paid plan includes unlimited warmup in the Regular pool. The Premium pool is optional.'],
  ['What is the Premium pool?', `A separate warmup pool for established Google and Microsoft mailboxes that meet the inbox rate requirement. ${premiumPoolOptions} Business includes 250 slots and Agency Pro includes 1,000 shared across clients. Mailboxes that don’t qualify keep warming in the Regular pool.`],
  ['Is LinkedIn and social outreach included?', `${socialPricing} Every LinkedIn account includes lead search.`],
  ['Can I buy mailboxes and domains from Warmbly?', `Yes, on any paid plan. Google Workspace or Microsoft 365 mailboxes are ${mailboxPriceLadder}. Domains are sold at cost. Warmbly registers the domain, publishes its mail records, creates the mailboxes and connects them with warmup on. They are billed monthly from your workspace balance, apart from your plan.`],
  ['Is there really no mailbox limit?', 'Mailboxes are unlimited on every paid plan under fair use: one mailbox for every email a day your plan includes, so Grow holds 3,000 and Business 15,000. If you need more, ask from the connect dialog and we usually answer within a business day. Contacts are unlimited too, under fair use of up to 1,000,000 per workspace.'],
  ['Is there a free trial?', 'Yes. A new workspace gets 14 days free with no card: two mailboxes warming in the free pool, 20 cold emails a day, the unified inbox and campaigns. Each owner gets one trial, on their first workspace. After it, connecting and warming mailboxes needs a paid plan, from $29 a month, and nothing you set up is deleted. Workspaces that already had the free plan keep it.'],
  ['Can I pay for warmup only?', 'Not any more. The Warmup plan is no longer sold, and workspaces already on it keep it while they stay subscribed. Every paid plan includes unlimited warmup in the Regular pool.'],
  ['What does self-hosting cost?', 'Nothing. Warmbly is Apache 2.0, free to run on your own servers and fully functional on its own. Its warmup only pairs the mailboxes on your own instance, with no shared pool, and self-hosted instances do not link to the Warmbly Cloud pool. If deliverability is what you need, Warmbly Cloud is the better choice. Self-hosting suits experienced operators who want to own the whole stack: Warmbly does not support self-hosted instances, and help comes from the community on Discord.'],
  ['Is there a charge per seat?', 'No. Add as many teammates as you like. Roles and the audit log come with Business.'],
  ['Do you charge per client for agencies?', 'No. An agency plan covers every client workspace, with no limit on clients. Clients share one monthly send pool instead of a daily cap each, and you can add 50,000-send top-up packs when it runs low.'],
  ['Can I pay yearly?', 'Yes, with 20% off. Use the switch at the top of this page.'],
  ['Can I buy as a business?', 'Yes. Add your legal name and tax ID at checkout. They appear on your invoices, and reverse charge is applied where the rules allow it. Taxes are calculated from your billing address and shown before you pay.'],
  ['What is your refund policy?', 'A full refund within 14 days of a paid purchase if Warmbly didn’t work for you.'],
];
