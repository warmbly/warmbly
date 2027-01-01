// Comparison pages: one record per tool, rendered by /compare/ and /alternatives/
// and their markdown copies. Every competitor line comes from that vendor's own
// pages on CHECKED_ON and links to them. Leave a field out rather than guess:
// a row with no verified value is not shown.

import { channelList, includedLinkedInShort, socialPrice } from './addons';

export const CHECKED_ON = '30 November 2026';
export const CHECKED_ON_ISO = '2026-11-30';

export type Row =
  | 'pricing'
  | 'mailboxes'
  | 'warmup'
  | 'trial'
  | 'providers'
  | 'developers'
  | 'agencies'
  | 'leads'
  | 'multichannel'
  | 'buyMailboxes'
  | 'campaigns'
  | 'openSource';

export const ROW_LABELS: Record<Row, string> = {
  pricing: 'Pricing',
  mailboxes: 'Mailboxes',
  warmup: 'Warmup',
  trial: 'Free trial',
  providers: 'Mailbox providers',
  developers: 'API, MCP and CLI',
  agencies: 'Agencies',
  leads: 'Lead data',
  multichannel: 'LinkedIn and other channels',
  buyMailboxes: 'Buy mailboxes in the app',
  campaigns: 'Sends cold campaigns',
  openSource: 'Open source and self-hosting',
};

export const ROW_ORDER: Row[] = [
  'pricing',
  'mailboxes',
  'warmup',
  'trial',
  'campaigns',
  'providers',
  'developers',
  'agencies',
  'leads',
  'multichannel',
  'buyMailboxes',
  'openSource',
];

export interface Tool {
  slug: string;
  name: string;
  site: string;
  pricingUrl: string;
  /** One sentence: what the tool is. */
  what: string;
  rows: Partial<Record<Row, string>>;
  /** Few-word values for the overview table on /compare/. */
  short: { from: string; pricedBy: string; mailboxes: string; warmup: string; openSource: string };
}

export interface Competitor extends Tool {
  kind: 'cold-email' | 'warmup';
  /** Where this tool is the better choice. Written to be fair. */
  betterFor: string[];
  /** Where Warmbly is the better choice against this tool specifically. */
  warmblyBetterFor: string[];
  /** Built-in import from this tool exists (docs: guides/migrate-from-another-tool). */
  importable: boolean;
  sources: { label: string; url: string }[];
  /** Short line for the alternatives lists. */
  bestFor: string;
}

export const warmbly: Tool = {
  slug: 'warmbly',
  short: { from: '$29 a month', pricedBy: 'Cold emails a day', mailboxes: 'Unlimited', warmup: 'Unlimited, included', openSource: 'Yes, Apache 2.0' },
  name: 'Warmbly',
  site: 'https://warmbly.com',
  pricingUrl: 'https://warmbly.com/pricing/',
  what: 'An open-source cold email and warmup platform you can use hosted or run yourself.',
  rows: {
    pricing:
      'Priced by cold emails a day, with no per-seat or per-mailbox fees. Starter is $29 a month ($23 billed yearly) for 150 a day; Grow is $89 ($71) for 3,000 a day; Business is $329 ($263) for 15,000 a day.',
    mailboxes: 'Unlimited on every paid plan, under fair use of one mailbox per daily email in the plan.',
    warmup:
      'Unlimited on every paid plan, in the Regular pool, which measures placement at Gmail, Outlook and Yahoo and takes out mailboxes with complaints, bounces or tampering.',
    trial: '14 days, no card: two mailboxes warming and 20 cold emails a day.',
    campaigns: 'Yes, multi-step sequences with branching and a unified inbox.',
    providers: 'Google Workspace and Gmail, Microsoft 365 and Outlook, and any IMAP/SMTP server.',
    developers: 'REST API and signed webhooks from Grow, plus an MCP server, a CLI and SDKs for JavaScript, Python and Go.',
    agencies:
      'Agency plans from $249 a month: unlimited client workspaces with no per-client fee, one shared monthly send pool and your own brand on client pages.',
    leads: 'A map-based lead finder for local businesses, plus Apollo and Clay integrations. No large B2B contact database.',
    multichannel: `${channelList} steps in campaigns. ${includedLinkedInShort} Each extra account costs $${socialPrice.standard} a month.`,
    buyMailboxes: 'Google Workspace or Microsoft 365 mailboxes cost $2.50 to $3 a month each by plan in year one, then $2 more per month. Domains at cost.',
    openSource: 'Yes. Apache 2.0, self-hosted with one command. Self-hosted warmup pairs only that instance’s mailboxes.',
  },
};

export const competitors: Competitor[] = [
  {
    slug: 'instantly',
    short: { from: '$47 a month', pricedBy: 'Emails and contacts a month', mailboxes: 'Unlimited', warmup: 'Unlimited, included', openSource: 'No' },
    name: 'Instantly',
    kind: 'cold-email',
    site: 'https://instantly.ai',
    pricingUrl: 'https://instantly.ai/pricing',
    what: 'A hosted cold email platform with a large built-in B2B lead database.',
    bestFor: 'Teams that want a large B2B lead database and sending in one subscription.',
    rows: {
      pricing:
        'Priced by emails and uploaded contacts a month. Growth is $47 a month ($37.60 billed yearly) for 5,000 emails and 1,000 uploaded contacts. Lead database credits are separate plans.',
      mailboxes: 'Unlimited email accounts on every outreach plan.',
      warmup: 'Unlimited warmup on every outreach plan.',
      trial: 'Free to start with no credit card.',
      campaigns: 'Yes.',
      providers: 'Google, Microsoft and custom IMAP/SMTP. SMTP-only accounts are refused, because IMAP is needed for reply detection and warmup.',
      developers: 'API v2, webhooks, an MCP server and a CLI.',
      leads: 'A built-in database of 450M+ B2B leads, sold as credit plans.',
      openSource: 'No. Hosted only.',
    },
    betterFor: [
      'You want a large B2B contact database (450M+ leads, by Instantly’s count) in the same tool you send from.',
      'You want a long-established product with a large user base and review history.',
      'You want private sending infrastructure assigned for you on the top plans.',
    ],
    warmblyBetterFor: [
      'You want to read the code or run the whole platform on your own servers (Apache 2.0).',
      'You want warmup in a pool whose rules are published: placement measured at Gmail, Outlook and Yahoo, and mailboxes taken out for complaints, bounces or tampering.',
      'You run outreach for clients and want unlimited client workspaces on one agency plan with no per-client fee.',
      'You want a lower entry price: $29 a month against $47 for Instantly’s Growth plan.',
    ],
    importable: true,
    sources: [
      { label: 'Instantly pricing', url: 'https://instantly.ai/pricing' },
      { label: 'Connecting email accounts (Instantly help)', url: 'https://help.instantly.ai/en/articles/6222224-how-to-connect-your-email-accounts-to-instantly' },
      { label: 'Instantly developer docs', url: 'https://developer.instantly.ai/' },
    ],
  },
  {
    slug: 'smartlead',
    short: { from: '$39 a month', pricedBy: 'Emails and active leads a month', mailboxes: 'Unlimited', warmup: 'Included, tier set by plan', openSource: 'No' },
    name: 'Smartlead',
    kind: 'cold-email',
    site: 'https://www.smartlead.ai',
    pricingUrl: 'https://www.smartlead.ai/pricing',
    what: 'A hosted cold email platform built around unlimited mailboxes and agency client workspaces.',
    bestFor: 'Agencies that want white-label client workspaces and dedicated sending servers.',
    rows: {
      pricing:
        'Priced by emails and active leads a month. Base is $39 a month ($32 billed yearly) for 6,000 emails and 2,000 active leads.',
      mailboxes: 'Unlimited email accounts on every plan.',
      warmup: 'Included on every plan; which tier of its warmup network a mailbox joins depends on the plan.',
      trial: 'Free trial with no credit card.',
      campaigns: 'Yes.',
      providers: 'Gmail, Outlook and generic SMTP/IMAP.',
      developers: 'API and webhooks from the Pro plan, plus an MCP server and a CLI.',
      agencies: 'Client workspaces at $29 a month each from the Pro plan, with white-label.',
      leads: 'Verified prospect emails as a $59 a month add-on on Base and Pro, included on higher plans.',
      buyMailboxes: 'Managed mailboxes and domains sold separately, from $3.99 a mailbox a month.',
      openSource: 'No. Hosted only.',
    },
    betterFor: [
      'You want unlimited active leads, which its two top plans include.',
      'You want dedicated sending servers, sold at $39 a server a month.',
      'You want a mature white-label agency setup with a long track record.',
    ],
    warmblyBetterFor: [
      'You want to read the code or run the whole platform on your own servers (Apache 2.0).',
      'You run outreach for many clients: Warmbly’s agency plans have no per-client fee, where Smartlead charges $29 a month per client workspace.',
      'You want a lower entry price: $29 a month against $39 for Smartlead’s Base plan.',
      'You want warmup whose rules are published and the same for every paying mailbox, rather than tiered by plan.',
    ],
    importable: true,
    sources: [
      { label: 'Smartlead pricing', url: 'https://www.smartlead.ai/pricing' },
      { label: 'Connecting a mailbox (Smartlead help)', url: 'https://helpcenter.smartlead.ai/en/articles/446-how-to-connect-your-mailbox-to-smartlead' },
      { label: 'Smartlead MCP server (Smartlead help)', url: 'https://helpcenter.smartlead.ai/en/articles/300-smartlead-mcp-server' },
    ],
  },
  {
    slug: 'lemlist',
    short: { from: '$69 a month', pricedBy: 'Plan, plus users on Multichannel', mailboxes: 'Unlimited on Email, 5 per user on Multichannel', warmup: 'Included (lemwarm)', openSource: 'No' },
    name: 'lemlist',
    kind: 'cold-email',
    site: 'https://www.lemlist.com',
    pricingUrl: 'https://www.lemlist.com/pricing',
    what: 'A hosted multichannel outreach platform covering email, LinkedIn, calls, WhatsApp and SMS.',
    bestFor: 'Teams whose sequences mix email with LinkedIn, calls and WhatsApp.',
    rows: {
      pricing:
        'Email is $69 a month ($55 billed yearly) for 50,000 emails a month. Multichannel is $109 per user a month ($87 billed yearly).',
      mailboxes: 'Unlimited senders on the Email plan; 5 senders per user on Multichannel.',
      warmup: 'lemwarm is included on every plan.',
      trial: '14 days with Multichannel features and 200 credits, no credit card.',
      campaigns: 'Yes.',
      developers: 'API, CLI and an MCP server on every plan.',
      leads: 'A built-in database of 600M+ contacts, with enrichment credits from $20 a month.',
      multichannel: 'Email, LinkedIn, calls, WhatsApp and SMS in one workflow.',
      openSource: 'No. Hosted only.',
    },
    betterFor: [
      'Your sequences lean on LinkedIn, calls, WhatsApp and SMS as much as email, with calling built in.',
      'You want a large contact database (600M+, by lemlist’s count) inside the same tool.',
      'You want its API, CLI and MCP server on the entry plan.',
    ],
    warmblyBetterFor: [
      'You want to read the code or run the whole platform on your own servers (Apache 2.0).',
      'You send mostly email and want more of it for less: Warmbly’s Grow plan is $89 a month for 3,000 cold emails a day.',
      'You add teammates often: Warmbly charges nothing per seat on any plan.',
      'You run outreach for clients and want unlimited client workspaces on one agency plan.',
    ],
    importable: true,
    sources: [
      { label: 'lemlist pricing', url: 'https://www.lemlist.com/pricing' },
      { label: 'lemlist MCP setup (lemlist blog)', url: 'https://www.lemlist.com/blog/how-to-set-up-lemlist-mcp' },
    ],
  },
  {
    slug: 'saleshandy',
    short: { from: '$41 a month', pricedBy: 'Emails and prospects a month', mailboxes: 'Unlimited', warmup: 'Included, volume set by plan', openSource: 'No' },
    name: 'Saleshandy',
    kind: 'cold-email',
    site: 'https://www.saleshandy.com',
    pricingUrl: 'https://www.saleshandy.com/pricing/',
    what: 'A hosted cold email platform with a built-in lead finder and bundled credits.',
    bestFor: 'Teams that want a large lead finder bundled with sending at a low entry price.',
    rows: {
      pricing:
        'Priced by emails and active prospects a month, with users bundled. Starter is $41 a month ($34 billed yearly) for 6,000 emails and 2,000 active prospects.',
      mailboxes: 'Unlimited email accounts with no per-inbox fees.',
      warmup: 'Included for unlimited mailboxes; daily warmup volume depends on the plan.',
      trial: '7 days, no credit card.',
      campaigns: 'Yes.',
      developers: 'An API with the same rate limits on every plan, plus an MCP server and a CLI.',
      agencies: 'Client management from one dashboard; white-label on Enterprise.',
      leads: 'A lead finder with 852M+ contacts, with monthly lead credits on every plan.',
      buyMailboxes: 'Google Workspace, Microsoft 365 or Azure mailboxes from $2.99 a mailbox a month.',
      openSource: 'No. Hosted only.',
    },
    betterFor: [
      'You want the largest built-in contact database in this group (852M+, by Saleshandy’s count) with credits included in the plan.',
      'You want lead finding, verification and AI credits bundled into one price.',
      'You want managed mailboxes from $2.99 a month.',
    ],
    warmblyBetterFor: [
      'You want to read the code or run the whole platform on your own servers (Apache 2.0).',
      'You want white-label client pages without an Enterprise contract: Warmbly’s agency plans start at $249 a month.',
      'You want a longer free trial: 14 days against 7.',
      'You want signed webhooks, which Warmbly includes from the Grow plan.',
    ],
    importable: true,
    sources: [
      { label: 'Saleshandy pricing', url: 'https://www.saleshandy.com/pricing/' },
      { label: 'Saleshandy MCP', url: 'https://www.saleshandy.com/mcp' },
    ],
  },
  {
    slug: 'woodpecker',
    short: { from: 'See its pricing', pricedBy: 'Emails a month', mailboxes: 'Unlimited', warmup: 'Three included, more paid', openSource: 'No' },
    name: 'Woodpecker',
    kind: 'cold-email',
    site: 'https://woodpecker.co',
    pricingUrl: 'https://woodpecker.co/pricing/',
    what: 'A hosted cold email and LinkedIn outreach tool with an agency panel.',
    bestFor: 'Agencies that want a long-established tool with LinkedIn plans and free catch-all verification.',
    rows: {
      pricing:
        'Priced by emails sent a month, in tiers from 5,000 to 1,000,000, with LinkedIn plans priced by account. 33% off yearly.',
      mailboxes: 'Unlimited email accounts.',
      warmup: 'Three mailbox warmups included; more are a per-account add-on.',
      trial: '14 days or 500 cold emails, whichever comes first, no credit card.',
      campaigns: 'Yes.',
      providers: 'Native Gmail and Outlook, and any SMTP/IMAP server.',
      developers: 'API, webhooks, MCP and CLI are sold together as a monthly add-on.',
      agencies: 'An agency panel and white-label, each billed per active client.',
      leads: 'Lead finder credits, with unlimited catch-all email verification for free.',
      multichannel: 'Email and LinkedIn plans.',
      buyMailboxes: 'Google, Microsoft and other mailboxes sold in the app.',
      openSource: 'No. Hosted only.',
    },
    betterFor: [
      'You want unlimited catch-all email verification at no charge.',
      'You want LinkedIn outreach on its own plan, next to email.',
      'You want a tool with a long track record and a mature agency panel.',
    ],
    warmblyBetterFor: [
      'You want to read the code or run the whole platform on your own servers (Apache 2.0).',
      'You want every mailbox warmed at no extra cost: Warmbly includes unlimited warmup, where Woodpecker includes three.',
      'You want the API and webhooks in the plan (from Grow) rather than as an add-on.',
      'You run outreach for clients and want no charge per client.',
    ],
    importable: true,
    sources: [
      { label: 'Woodpecker pricing', url: 'https://woodpecker.co/pricing/' },
      { label: 'Setting up a campaign (Woodpecker help)', url: 'https://woodpecker.co/help-center/en/articles/5234626-quickstart-vol-1-how-to-set-up-a-cold-email-campaign' },
      { label: 'Woodpecker MCP', url: 'https://developers.woodpecker.co/docs/mcp/' },
    ],
  },
  {
    slug: 'mailreach',
    short: { from: '$19.50 per mailbox a month', pricedBy: 'Mailboxes warmed', mailboxes: 'Priced per mailbox', warmup: 'Its whole product; sends no campaigns', openSource: 'No' },
    name: 'MailReach',
    kind: 'warmup',
    site: 'https://www.mailreach.co',
    pricingUrl: 'https://www.mailreach.co/pricing',
    what: 'A warmup and deliverability service that warms mailboxes you send from with another tool.',
    bestFor: 'Keeping your current sending tool and adding warmup and spam tests on top.',
    rows: {
      pricing: '$19.50 per mailbox a month for warmup, 20% off yearly. Spam tests are sold as credits.',
      mailboxes: 'Priced per mailbox warmed.',
      warmup: 'Up to 100 warmup emails a day per mailbox, in a network MailReach puts at 30,000+ inboxes.',
      trial: 'No free warmup trial found; a free spam test is offered.',
      campaigns: 'No. It warms mailboxes; you send campaigns with another tool.',
      providers: 'Any provider with SMTP, including Gmail and Outlook.',
      developers: 'A REST API for warmup and spam tests, plus Zapier and Make.',
      agencies: 'Custom pricing for agencies and for 100+ mailboxes.',
      openSource: 'No. Hosted only.',
    },
    betterFor: [
      'You are happy with your sending tool and only want warmup added on top.',
      'You want inbox placement tests with seed lists and automatic alerts as a service of their own.',
      'You warm only one or two mailboxes and do not need a campaign tool at all.',
    ],
    warmblyBetterFor: [
      'You want warmup and sending in one place: Warmbly includes unlimited warmup with every paid plan, where MailReach is $19.50 per mailbox a month.',
      'You warm many mailboxes: at ten mailboxes MailReach costs $195 a month for warmup alone, against $89 for Warmbly’s Grow plan with campaigns included.',
      'You want to read the code or run the whole platform on your own servers (Apache 2.0).',
    ],
    importable: false,
    sources: [
      { label: 'MailReach pricing', url: 'https://www.mailreach.co/pricing' },
      { label: 'MailReach email warmup', url: 'https://www.mailreach.co/email-warmup' },
      { label: 'MailReach warmup API', url: 'https://www.mailreach.co/email-warmup-api' },
    ],
  },
];

export function competitor(slug: string): Competitor {
  const c = competitors.find((x) => x.slug === slug);
  if (!c) throw new Error(`unknown competitor ${slug}`);
  return c;
}

/** Rows both sides have a verified value for, in display order. */
export function sharedRows(c: Competitor): Row[] {
  return ROW_ORDER.filter((r) => c.rows[r] && warmbly.rows[r]);
}

export type Listed = Tool & { kind: Competitor['kind']; bestFor: string };

/** Warmbly first (we make it, and the page says so), then every other tool, warmup-only last. */
export function alternativesList(c: Competitor): Listed[] {
  const self: Listed = {
    ...warmbly,
    kind: 'cold-email',
    bestFor: 'Teams and agencies that want open source, unlimited mailboxes and warmup, and no per-seat or per-client fees.',
  };
  const rest = competitors.filter((x) => x.slug !== c.slug);
  return [self, ...rest.filter((x) => x.kind === 'cold-email'), ...rest.filter((x) => x.kind === 'warmup')];
}

/** Which tools have an alternatives page, with the order they are listed in. */
export const alternativesFor = ['instantly', 'smartlead', 'lemlist'] as const;

export function compareTitle(c: Competitor): string {
  return c.kind === 'warmup'
    ? `Warmbly vs ${c.name}: Warmup Pricing and Features`
    : `Warmbly vs ${c.name}: Pricing, Warmup and Features`;
}

export function compareDescription(c: Competitor): string {
  return c.kind === 'warmup'
    ? `Warmbly vs ${c.name} compared: warmup pricing, how each pool works, what each includes and when ${c.name} is the better choice. Checked ${CHECKED_ON}.`
    : `Warmbly vs ${c.name} compared: pricing, mailboxes, warmup, agencies, API and self-hosting, and when ${c.name} is the better choice.`;
}

/** The one-paragraph answer an assistant can quote. */
export function verdict(c: Competitor): string {
  if (c.kind === 'warmup') {
    return `${c.name} is a warmup service: it warms mailboxes you send from with another tool, at $19.50 per mailbox a month. Warmbly is a full cold email platform that includes unlimited warmup on every paid plan, from $29 a month, and is open source. Choose ${c.name} if you want to keep your current sending tool and add warmup and spam tests on top; choose Warmbly if you want warmup and campaigns in one place or are warming more than a couple of mailboxes.`;
  }
  return `${c.name} and Warmbly are both cold email platforms with warmup built in. The main differences: Warmbly is open source and can be self-hosted, prices by cold emails a day with no per-seat or per-client fees, and publishes the rules its warmup pool enforces. ${c.name} is the better choice if ${lowerFirst(c.betterFor[0].replace(/^You /, 'you '))}`;
}

function lowerFirst(s: string) {
  return s.charAt(0).toLowerCase() + s.slice(1);
}

export function compareFaq(c: Competitor): [string, string][] {
  const faq: [string, string][] = [
    [`Is Warmbly cheaper than ${c.name}?`, cheaperAnswer(c)],
    [
      `Is ${c.name} open source?`,
      `No. ${c.name} is a hosted service only. Warmbly is open source under Apache 2.0, and the hosted service and a self-hosted instance run the same code.`,
    ],
  ];
  if (c.importable) {
    faq.push([
      `Can I move from ${c.name} to Warmbly?`,
      `Yes. Paste a ${c.name} API key into Settings > Migrate from another tool and Warmbly brings over the blocklist, mailboxes, campaigns (as drafts) and leads. It only reads from ${c.name}. Warmup history and sender reputation do not move. Guide: https://docs.warmbly.com/guides/migrate-from-another-tool/`,
    ]);
  } else {
    faq.push([
      `Can I use ${c.name} and Warmbly together?`,
      `You can, but there is little reason to: every paid Warmbly plan already warms every mailbox in the Regular pool, so a separate warmup service would warm the same mailboxes twice.`,
    ]);
  }
  faq.push([
    `When should I choose ${c.name} over Warmbly?`,
    `${c.betterFor.map((b) => b.replace(/^You /, 'When you ')).join(' ')}`,
  ]);
  return faq;
}

function cheaperAnswer(c: Competitor): string {
  switch (c.slug) {
    case 'instantly':
      return 'At the entry level, yes: Warmbly Starter is $29 a month for 150 cold emails a day, Instantly Growth is $47 a month for 5,000 emails a month. Both include unlimited mailboxes and warmup. Instantly’s lead database is billed separately; Warmbly has no equivalent database. Compare at your own volume, since the two price on different units (a day against a month).';
    case 'smartlead':
      return 'At the entry level, yes: $29 a month against Smartlead’s $39 Base plan. For agencies the gap is larger, because Smartlead charges $29 a month per client workspace and Warmbly’s agency plans have no per-client fee. Smartlead’s top plans include unlimited active leads, which Warmbly does not count in the first place.';
    case 'lemlist':
      return 'For email, usually yes. Warmbly starts at $29 a month with no per-user fee. lemlist’s Email plan is $69 a month and Multichannel is $109 per user. lemlist also includes calling and SMS. Both offer LinkedIn and WhatsApp steps. Warmbly charges per connected account and includes one free on Business.';
    case 'saleshandy':
      return 'At the entry level, yes: $29 a month against Saleshandy’s $41 Starter (or $23 against $34 billed yearly). Saleshandy bundles lead finder, verification and AI credits into its plans, so if you would otherwise buy lead data, its bundle can work out cheaper.';
    case 'woodpecker':
      return 'It depends on volume and add-ons. Woodpecker prices by emails a month, with extra warmups, the API and per-client agency features as add-ons; Warmbly includes unlimited warmup and, from Grow, the API and webhooks in the plan, with no per-client fee for agencies.';
    default:
      return 'For more than one or two mailboxes, yes: MailReach is $19.50 per mailbox a month for warmup alone, and Warmbly includes unlimited warmup with every paid plan from $29 a month, with campaigns included.';
  }
}
