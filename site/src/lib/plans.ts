// The plan catalogue the marketing site shows, in one place so the pricing page,
// its structured data and the markdown copies for agents cannot disagree.
// Prices and volumes mirror web/src/lib/plans.ts.

import { mailboxPrice, money, socialLine, socialPrice } from './addons';

// What a mailbox bought in the app costs a month on each plan tier.
const boxes = (n: number) => `Mailboxes bought in the app at ${money(n)} each a month`;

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
  /** An add-on the plan includes, shown as a badge on its card. */
  included?: string;
}

export const plans: Plan[] = [
  { name: 'Starter', price: 29, annual: 23, perDay: 150, sends: '150', href: 'https://app.warmbly.com/auth/register?plan=starter', summary: 'For small teams starting cold outreach.' },
  { name: 'Grow', price: 89, annual: 71, perDay: 3_000, sends: '3,000', href: 'https://app.warmbly.com/auth/register?plan=grow', summary: 'For teams sending from many mailboxes.' },
  { name: 'Business', price: 329, annual: 263, perDay: 15_000, sends: '15,000', href: 'https://app.warmbly.com/auth/register?plan=business', summary: 'For established teams at real volume.', featured: true, included: '250 Premium pool slots' },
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
      ['Mailboxes bought in the app', ...Array(4).fill(`${money(mailboxPrice.standard)} each a month`)],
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
      ['LinkedIn and social steps', ...Array(4).fill(`${money(socialPrice.standard)} an account a month`)],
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

// The Premium pool add-on: a size is how many of a workspace's mailboxes may
// hold a slot. Mirrors models.PremiumPoolSizes in internal/models/premium_pool.go.
export interface PremiumPoolSize {
  mailboxes: number;
  /** Monthly price in USD. */
  monthly: number;
}

export const premiumPoolSizes: PremiumPoolSize[] = [
  { mailboxes: 250, monthly: 149 },
  { mailboxes: 500, monthly: 290 },
  { mailboxes: 1_000, monthly: 490 },
  { mailboxes: 2_500, monthly: 990 },
  { mailboxes: 5_000, monthly: 1_690 },
  { mailboxes: 10_000, monthly: 2_890 },
  { mailboxes: 25_000, monthly: 5_990 },
  { mailboxes: 50_000, monthly: 9_990 },
];

/** Above the last size, each further block of mailboxes adds this much a month. */
export const premiumPoolBlock: PremiumPoolSize = { mailboxes: 10_000, monthly: 1_490 };
/** A year costs this many months: two months free. */
export const premiumPoolYearlyMonths = 10;

export const usd = (n: number) => `$${n.toLocaleString('en-US')}`;
export const count = (n: number) => n.toLocaleString('en-US');

// The bar a mailbox meets to take a slot, and how slots are filled, included and billed.
export const premiumPoolFacts: [string, string][] = [
  ['Who qualifies', 'A Google or Microsoft mailbox that has been in the pool for at least 30 days, is in good standing, and has an inbox rate of 90% or more at Google, Microsoft and Yahoo over at least 20 verified warmup deliveries in the last 7 days. It keeps its slot until that rate drops below 85%.'],
  ['Filling slots', 'Every 15 minutes Warmbly fills your slots from the mailboxes that qualify: those you set to Prefer first, then those already in, then the busiest. A mailbox set to Never stays out, and the rest keep warming in the Regular pool.'],
  ['Included', 'Business includes 250 slots. Agency Pro includes 1,000, shared across its client workspaces. Moving up costs the difference to the included size.'],
  ['Billing', 'A line on your plan’s subscription, at the same interval. A larger size is invoiced straight away, prorated, and a smaller one is credited on the next invoice. A year costs ten months.'],
];

export const pricingFaq: [string, string][] = [
  ['Do you charge per email sent?', 'No. Each plan includes a daily send budget. Unused volume doesn’t carry over to the next day.'],
  ['Is warmup charged separately?', 'No. Warmup is unlimited on every paid plan and runs in the Regular pool. The Premium pool is an optional add-on, priced by how many of your mailboxes may hold a slot.'],
  ['What is the Premium pool?', 'A separate warmup pool of established Google and Microsoft mailboxes that meet a placement bar. You choose a number of slots, from 250 for $149 a month, and Warmbly fills them with your mailboxes that qualify, while the rest keep warming in the Regular pool. Business includes 250 slots and Agency Pro 1,000. Like any warmup, it does not guarantee where your mail lands.'],
  ['Is LinkedIn and social outreach included?', 'It’s an add-on. Each connected LinkedIn, Instagram, WhatsApp, Telegram or Facebook account is $49 a month, $32 on Agency and $19 on Agency Pro, and its steps run in the same campaigns as your email. LinkedIn lead search is included with every LinkedIn account.'],
  ['Can I buy mailboxes and domains from Warmbly?', 'Yes, on any paid plan. Google Workspace or Microsoft 365 mailboxes are $3 each a month, $2.80 on Agency and $2.50 on Agency Pro, and domains are sold at cost. Warmbly registers the domain, publishes its mail records, creates the mailboxes and connects them with warmup on. They are billed monthly from your workspace balance, apart from your plan.'],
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
