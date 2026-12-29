// What Warmbly is, stated once for structured data and the agent-facing text
// files (/llms.txt, /llms-full.txt, the .md page copies). Keep every line
// true of the product as shipped; the docs are the source for each one.
import { agencyPlans, plans, premiumPoolOptions, type Plan } from './plans';
import { includedLinkedIn, mailboxPriceLadder, socialPricing } from './addons';

export const SITE = 'https://warmbly.com';
export const DOCS = 'https://docs.warmbly.com';
export const APP = 'https://app.warmbly.com';

export const oneLiner =
  'Warmbly is an open-source (Apache 2.0) cold email, email warmup and multichannel outreach platform: it warms mailboxes in a shared, policed pool, sends multi-step campaigns from unlimited mailboxes with optional LinkedIn and social steps, and collects every reply in one inbox. Use the hosted cloud or self-host it with one command.';

export const featureList = [
  'Email warmup in a shared pool of real mailboxes, starting at 10 emails a day and ramping by one a day to 40',
  'Spam placement measured at Gmail, Outlook and Yahoo, with quarantine for complaints, bounces and tampering',
  'Unlimited mailboxes and unlimited warmup on every paid plan',
  'Premium pool warmup for 250 slots or unlimited qualifying Google and Microsoft mailboxes',
  'Google Workspace, Microsoft 365 and any IMAP/SMTP mailbox',
  `Domains and Google Workspace or Microsoft 365 mailboxes bought in the app, set up and connected with warmup on, at ${mailboxPriceLadder}, with domains at cost`,
  'Multi-step sequences with branching, sending windows and per-mailbox daily caps (50 a day by default)',
  `Social steps run alongside email in your campaigns. ${includedLinkedIn}`,
  'LinkedIn lead search across people search, Sales Navigator and Recruiter, included with every LinkedIn account',
  'Unified inbox across every mailbox and social account, with reply labels and an AI agent that drafts replies for approval',
  'Automations, analytics and a built-in CRM with pipelines, deals and tasks',
  'Remie, an AI assistant that searches your data and manages campaigns, sending only with your approval',
  'Embeddable lead capture forms',
  'Inbox placement tests, suppression lists and one-click unsubscribe',
  'Agency plans with unlimited client workspaces, a shared monthly send pool and a branded client portal',
  'REST API, signed webhooks, SDKs for JavaScript, Python and Go, a CLI and an MCP server for AI agents',
  'Built-in import from Smartlead, Instantly, lemlist, Reply.io, Woodpecker, Mailshake, Saleshandy, Snov.io, Apollo and QuickMail',
  'Open source under Apache 2.0, self-hosted with one command',
];

/** Facts an assistant is most often asked for, as short label and answer pairs. */
export const keyFacts: [string, string][] = [
  ['License', 'Apache 2.0. Source at https://github.com/warmbly/warmbly.'],
  ['Self-host', 'curl -fsSL https://warmbly.com/install.sh | sh (Docker, no cloud account needed). Self-hosted warmup pairs only the mailboxes on that instance; self-hosted instances are community supported.'],
  ['Hosted price', 'From $29 a month (Starter, 150 cold emails a day). 20% off yearly. No per-seat or per-mailbox fees.'],
  ['Mailboxes', 'Unlimited on every paid plan, under fair use of one mailbox per daily email the plan includes.'],
  ['Warmup', 'Unlimited on every paid plan, in the Regular pool. Starts at 10 a day, adds one a day, tops out at 40; most mailboxes settle in 3 to 6 weeks.'],
  ['Premium pool', `A second warmup pool for established Google and Microsoft mailboxes with a 90% inbox rate at Google, Microsoft and Yahoo. ${premiumPoolOptions} Business includes 250 slots and Agency Pro includes 1,000 shared across clients. It does not guarantee inbox placement. Details at ${SITE}/pricing/#premium-pool.`],
  ['Free trial', '14 days, no card: two mailboxes warming in the free pool and 20 cold emails a day.'],
  ['Mailbox providers', 'Google Workspace and Gmail, Microsoft 365 and Outlook, and any IMAP/SMTP server.'],
  ['Default sending limit', '50 cold emails a day per mailbox, adjustable.'],
  ['Buying mailboxes', `Domains and Google Workspace or Microsoft 365 mailboxes can be bought inside Warmbly: ${mailboxPriceLadder}, domains at cost, registered, authenticated (MX, SPF, DKIM, DMARC) and connected with warmup on. Needs a paid plan. Details at https://warmbly.com/mailboxes/.`],
  ['LinkedIn and social', `Social steps run alongside email in your campaigns. Replies land in the unified inbox. ${socialPricing} Every LinkedIn account includes lead search. Details at https://warmbly.com/social/.`],
  ['Integrations', 'HubSpot, Salesforce, Pipedrive, Close, Slack, Discord, Zapier, Make, n8n, Calendly and Cal.com.'],
  ['API', 'REST at https://api.warmbly.com/v1 with bearer API keys; OpenAPI at https://docs.warmbly.com/openapi.json. API and webhooks from the Grow plan.'],
  ['MCP server', 'https://api.warmbly.com/v1/mcp (streamable HTTP, OAuth 2.1 or an API key). Claude Code: claude mcp add --transport http warmbly https://api.warmbly.com/v1/mcp'],
  ['CLI', 'curl -fsSL https://warmbly.com/cli.sh | sh (macOS, Linux); irm https://warmbly.com/cli.ps1 | iex (Windows).'],
  ['Switching', 'Built-in import of the blocklist, mailboxes, campaigns and leads from Smartlead, Instantly, lemlist, Reply.io, Woodpecker, Mailshake, Saleshandy, Snov.io, Apollo and QuickMail with an API key.'],
  ['Company', 'Mindroot Ltd, London, UK (company no. 16543299). Hosted data in AWS us-east-1. Contact team@warmbly.com.'],
];

function money(n: number) {
  return `$${n.toLocaleString('en-US')}`;
}

function planDescription({ summary, included }: Pick<Plan, 'summary' | 'included'>) {
  return included?.length ? `${summary} Includes ${included.map((benefit) => benefit.label).join(' and ')}.` : summary;
}

/** One markdown line per plan, monthly and yearly. */
export function planLines(): string[] {
  const self = plans.map((p) =>
    p.price === null
      ? `- ${p.name}: custom price, ${p.sends} cold emails a day. ${p.summary}`
      : `- ${p.name}: ${money(p.price)}/month, or ${money(p.annual!)}/month billed yearly. ${p.sends} cold emails a day. ${planDescription(p)}`,
  );
  const agency = agencyPlans.map((p) =>
    p.price === null
      ? `- ${p.name} (agency): custom price, ${p.poolLabel} sends a month shared by every client. ${p.summary}`
      : `- ${p.name} (agency): ${money(p.price)}/month, or ${money(p.annual!)}/month billed yearly. ${p.poolLabel} sends a month shared by every client. ${p.summary}`,
  );
  return [...self, ...agency];
}

/** SoftwareApplication structured data with a real Offer per priced plan. */
export function softwareApplicationJsonLd() {
  const offers = [...plans, ...agencyPlans].flatMap((p) =>
    p.price === null
      ? []
      : [
          {
            '@type': 'Offer',
            name: p.name,
            price: String(p.price),
            priceCurrency: 'USD',
            url: `${SITE}/pricing/`,
            availability: 'https://schema.org/InStock',
            priceSpecification: {
              '@type': 'UnitPriceSpecification',
              price: String(p.price),
              priceCurrency: 'USD',
              unitCode: 'MON',
              referenceQuantity: { '@type': 'QuantitativeValue', value: 1, unitCode: 'MON' },
            },
            description: planDescription(p),
          },
        ],
  );
  const prices = offers.map((o) => Number(o.price));
  return {
    '@context': 'https://schema.org',
    '@type': 'SoftwareApplication',
    '@id': `${SITE}#software`,
    name: 'Warmbly',
    applicationCategory: 'BusinessApplication',
    applicationSubCategory: 'Cold email and email warmup',
    operatingSystem: 'Web, Linux (self-hosted with Docker)',
    url: SITE,
    downloadUrl: 'https://github.com/warmbly/warmbly',
    installUrl: `${SITE}/install.sh`,
    softwareHelp: DOCS,
    license: 'https://www.apache.org/licenses/LICENSE-2.0',
    isAccessibleForFree: true,
    description: oneLiner,
    featureList,
    publisher: { '@id': `${SITE}#org` },
    offers: {
      '@type': 'AggregateOffer',
      priceCurrency: 'USD',
      lowPrice: String(Math.min(...prices)),
      highPrice: String(Math.max(...prices)),
      offerCount: offers.length,
      offers,
    },
  };
}
