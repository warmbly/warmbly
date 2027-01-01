// Plain-text and markdown copies of the site for AI assistants and agents:
// /llms.txt (llmstxt.org), /llms-full.txt and a .md twin of the key pages.
// Built from the same modules the HTML pages render, so the two cannot drift.
import { DOCS, SITE, featureList, keyFacts, oneLiner, planLines } from './product';
import { matrix, plans, premiumPoolBusinessRate, premiumPoolFacts, premiumPoolNote, premiumPoolSizes, premiumPoolYearlyMonths, pricingFaq, usd } from './plans';
import { faqGroups } from './faq';
import {
  addonLines,
  consentBases,
  mailboxFacts,
  mailboxesFaq,
  mailboxesSummary,
  ownDomainMethods,
  setupSteps,
  socialActions,
  socialBranches,
  socialFacts,
  socialFaq,
  socialSummary,
} from './addons';
import {
  CHECKED_ON,
  ROW_LABELS,
  alternativesFor,
  alternativesList,
  compareDescription,
  compareFaq,
  competitor,
  competitors,
  sharedRows,
  verdict,
  warmbly,
  type Competitor,
} from './competitors';
import { toolHref, tools } from './tools/registry';
import type { BlogPost } from './blog';

export function textResponse(body: string, type: 'text/plain' | 'text/markdown') {
  return new Response(body.trimEnd() + '\n', { headers: { 'Content-Type': `${type}; charset=utf-8` } });
}

const pages: [string, string, string][] = [
  ['Pricing', '/pricing/', 'Plans, daily send volumes, agency plans and what each includes'],
  ['Affiliates', '/affiliates/', 'Referral commissions, earnings calculator and partner application'],
  ['Email warmup', '/warmup/', 'How the warmup ramp, pools and health rules work'],
  ['Sending engine', '/sending/', 'Per-mailbox limits, pacing and sending windows'],
  ['Unified inbox', '/inbox/', 'Every mailbox’s replies in one inbox'],
  ['Campaigns', '/campaigns/', 'Multi-step sequences with branching'],
  ['Mailboxes and domains', '/mailboxes/', 'Buy domains and Google Workspace or Microsoft 365 mailboxes in the app, set up and connected with warmup on'],
  ['LinkedIn and social outreach', '/social/', 'LinkedIn, Instagram, WhatsApp, Telegram and Facebook steps in campaigns, LinkedIn lead search and social replies in the inbox'],
  ['Automations', '/automations/', 'Workflows triggered by replies and events'],
  ['Deliverability', '/deliverability/', 'Placement tests, suppression and authentication checks'],
  ['CRM', '/crm/', 'Pipelines, deals and tasks'],
  ['Developers', '/developers/', 'API, webhooks, SDKs, CLI and MCP server'],
  ['Integrations', '/integrations/', 'HubSpot, Salesforce, Pipedrive, Slack, Zapier and more'],
  ['Agencies', '/use-cases/agencies/', 'Agency plans and client workspaces'],
  ['FAQ', '/faq/', 'Answers about warmup, sending, data and billing'],
  ['Trust', '/trust/', 'Security, data handling and compliance'],
];

const docsLinks: [string, string, string][] = [
  ['Documentation', `${DOCS}/`, 'Product guides, fundamentals and API reference'],
  ['Docs for LLMs', `${DOCS}/llms.txt`, 'Index of every docs page in markdown'],
  ['Getting started with the API', `${DOCS}/api/`, 'Authentication, endpoints and errors'],
  ['OpenAPI spec', `${DOCS}/openapi.json`, 'Machine-readable REST API description'],
  ['MCP server', `${DOCS}/api/mcp/`, 'Use Warmbly from Claude, ChatGPT, Cursor and other MCP clients'],
  ['CLI', `${DOCS}/api/cli/`, 'The warmbly command-line client'],
  ['Self-host install', `${DOCS}/development/install/`, 'The one-command installer and its options'],
  ['Migrate from another tool', `${DOCS}/guides/migrate-from-another-tool/`, 'Import from Smartlead, Instantly, lemlist and others'],
  ['Buy mailboxes guide', `${DOCS}/guides/buy-mailboxes/`, 'Buying domains and mailboxes, setup, billing, renewals and transfers'],
  ['Social accounts guide', `${DOCS}/guides/social/`, 'Connecting social accounts, social steps, consent, LinkedIn search and pricing'],
  ['Email warmup guide', `${DOCS}/learn/email-warmup/`, 'How warmup works, from first principles'],
  ['Deliverability handbook', `${DOCS}/learn/deliverability/`, 'Inbox placement, authentication and reputation'],
];

function linkLine([name, href, note]: [string, string, string]) {
  const url = href.startsWith('http') ? href : `${SITE}${href}`;
  return `- [${name}](${url}): ${note}`;
}

/** /llms.txt: a short map of the site for an assistant deciding what to read. */
export function llmsTxt(posts: BlogPost[]): string {
  return [
    '# Warmbly',
    '',
    `> ${oneLiner}`,
    '',
    ...keyFacts.map(([k, v]) => `- ${k}: ${v}`),
    '',
    '## Product',
    '',
    ...pages.map(linkLine),
    `- [Sign up or sign in from an AI agent](${SITE}/auth.md): Open an account for someone, or connect theirs, from their email address`,
    `- [Product summary (markdown)](${SITE}/index.md): What Warmbly does, in one page`,
    `- [Pricing (markdown)](${SITE}/pricing.md): Every plan and price as plain text`,
    `- [Mailboxes and domains (markdown)](${SITE}/mailboxes.md): Buying domains and mailboxes in the app, as plain text`,
    `- [LinkedIn and social outreach (markdown)](${SITE}/social.md): Social accounts, steps, lead search and prices as plain text`,
    `- [FAQ (markdown)](${SITE}/faq.md): The site FAQ as plain text`,
    '',
    '## Free tools',
    '',
    'Browser tools with no account and no charge. Text and headers stay in the browser; DNS checks ask a public resolver directly.',
    '',
    `- [All free tools](${SITE}/tools/): Every tool on one page`,
    ...tools.map((t) => `- [${t.name}](${SITE}${toolHref(t)}): ${t.blurb}`),
    '',
    '## Compare',
    '',
    `- [Cold email software compared](${SITE}/compare/): Warmbly, Instantly, Smartlead, lemlist, Saleshandy, Woodpecker and MailReach side by side`,
    ...competitors.map((c) => `- [Warmbly vs ${c.name}](${SITE}/compare/warmbly-vs-${c.slug}.md): ${compareDescription(c)}`),
    ...alternativesFor.map((slug) => `- [${competitor(slug).name} alternatives](${SITE}/alternatives/${slug}.md): The main alternatives to ${competitor(slug).name} and who each suits`),
    '',
    '## Docs and API',
    '',
    ...docsLinks.map(linkLine),
    '- [MCP server](https://api.warmbly.com/v1/mcp): Streamable HTTP, OAuth 2.1 or an API key',
    '',
    '## Blog',
    '',
    ...posts.map((p) => `- [${p.data.title}](${SITE}/blog/${p.id}.md): ${p.data.description}`),
    '',
    '## Optional',
    '',
    `- [Everything above in one file](${SITE}/llms-full.txt): Product facts, plans, FAQ, comparisons and every blog post`,
    '- [Source code](https://github.com/warmbly/warmbly): Apache 2.0',
    `- [Changelog](${SITE}/changelog/): What shipped and when`,
  ].join('\n');
}

export function productMd(): string {
  return [
    '# Warmbly: open-source cold email and warmup platform',
    '',
    `> ${oneLiner}`,
    '',
    `Website: ${SITE}/ · Docs: ${DOCS}/ · Source: https://github.com/warmbly/warmbly`,
    '',
    '## What it does',
    '',
    ...featureList.map((f) => `- ${f}`),
    '',
    '## Key facts',
    '',
    ...keyFacts.map(([k, v]) => `- **${k}**: ${v}`),
    '',
    '## Plans',
    '',
    ...planLines(),
    '',
    `Full pricing: ${SITE}/pricing.md`,
    '',
    '## Getting started',
    '',
    `- Hosted: sign up at https://app.warmbly.com/auth/register (14-day trial, no card).`,
    '- Self-hosted: `curl -fsSL https://warmbly.com/install.sh | sh`, or add `--wizard` for an interactive install.',
    `- From an AI agent, with or without an account: follow ${SITE}/auth.md.`,
    '- From an MCP client: connect the MCP server at `https://api.warmbly.com/v1/mcp`, for example `claude mcp add --transport http warmbly https://api.warmbly.com/v1/mcp`.',
    '- From a terminal: `curl -fsSL https://warmbly.com/cli.sh | sh`, then `warmbly auth login`.',
  ].join('\n');
}

/** /auth.md: how an AI agent signs its person up, or in. Matches docs/api/cli.mdx#from-an-ai-agent. */
export function authMd(): string {
  return [
    '# Sign up or sign in to Warmbly from an AI agent',
    '',
    '> For an AI agent setting Warmbly up for someone. All you need is their email address. They need no account, browser or terminal to start, and never give you a password.',
    '',
    '## 1. Install the CLI',
    '',
    '```bash',
    'curl -fsSL https://warmbly.com/cli.sh | sh     # macOS, Linux. No root.',
    'irm https://warmbly.com/cli.ps1 | iex          # Windows',
    '```',
    '',
    'Run `warmbly auth status` first. If it is already signed in, tell them which account and workspace it uses, and skip to step 4 if that is the one they want. To replace it once they agree, add `--force` to the command in step 2. If it has no `--email` flag, run `warmbly upgrade`.',
    '',
    '## 2. Ask for their email address, then start',
    '',
    '```bash',
    'warmbly auth login --email jane@example.com',
    '```',
    '',
    'This emails them a 6-digit code, prints an approval link and returns. Send them both options in one message, for example:',
    '',
    '> Warmbly just emailed you a 6-digit code. Read it to me and I will set up your account. Already have an account? Approve here instead: https://app.warmbly.com/cli?code=K4TM-9RQD',
    '',
    'If the command prints only a link, no code was emailed: send the link alone.',
    '',
    `Tell a new person that sharing the code opens a Warmbly account in their name under the terms at ${SITE}/terms. Never guess an address or a code.`,
    '',
    '## 3. Finish with whichever they used',
    '',
    '```bash',
    'warmbly auth login --code 123456   # they read you the code: opens their account',
    'warmbly auth login --wait          # they approved the link: connects their account',
    '```',
    '',
    'Both last ten minutes. If the code answers that the address already has an account, they need to open the link. `--wait` returns after about 90 seconds if nobody has approved yet, and can be run again.',
    '',
    '## 4. Connect a mailbox',
    '',
    '```bash',
    'warmbly mailbox connect   # give them the `url` it answers with',
    'warmbly mailbox list      # shows the mailbox once it is connected',
    '```',
    '',
    'Give them the link. They sign in to their own mail provider there, with no Warmbly sign-in. Never ask for a mailbox password.',
    '',
    '## 5. What you can and cannot do',
    '',
    '- You can set up contacts, campaigns, templates, warmup and automations, and read results. Add `--json` to any command.',
    '- By default you cannot start a campaign, send or reply, share or email reports, buy domains, mailboxes or social seats, use their GraphKit tools, manage members or create keys. If you already know they want one of those, add `--scopes full` to the command in step 2, or name the scopes: the approval link then asks for them. A key from the code never holds them. To ask later, run `warmbly auth refresh --scopes full --no-wait`, give them the link, then run `warmbly auth login --wait`.',
    '- Confirm with them before every command that sends real mail, even once you are allowed to. Starting warmup on a mailbox sends real mail too, and the default key can do it.',
    '- The key is stored for the CLI on this machine. Do not print it or paste it into the chat.',
    '',
    '## Without a shell',
    '',
    'The same sign-in over HTTP, against `https://api.warmbly.com/v1`:',
    '',
    '1. `POST /auth/agent/start` with `{"email": "jane@example.com", "client_name": "Your agent\'s name"}`. Keep `session` and `device_code`, and send the person `verification_uri_complete`.',
    '2. With the code: `POST /auth/agent/verify` with `{"session": "<session>", "device_code": "<device_code>", "code": "123456"}` returns the API key in `token`, once.',
    '3. With the link: `POST /auth/cli/poll` with `{"device_code": "<device_code>"}` every `interval` seconds. It returns the key in `token` after they approve.',
    '',
    'Send the key as `Authorization: Bearer <token>`. If a start is refused with 403, 404, 429 or `agent_scopes_unavailable`, `POST /auth/cli/code` with `{"client_name": "Your agent\'s name", "scopes": 91301584639}`, or the scopes you need, opens the approval link alone.',
    '',
    'Both starts take `scopes`, a number. 91301584639 is the default set above and 546601697279 is full access, which only the link can grant.',
    '',
    '## More',
    '',
    `- [CLI reference](${DOCS}/api/cli/)`,
    `- [API reference](${DOCS}/openapi.json)`,
    '- MCP clients can connect to `https://api.warmbly.com/v1/mcp` with OAuth instead.',
    '- Self-hosted instance: add `--hostname <host>` to `warmbly auth login --email` in step 2. Its operator decides whether new accounts are open.',
  ].join('\n');
}

export function pricingMd(): string {
  const head = ['', ...plans.map((p) => p.name)];
  const rows = matrix.flatMap((g) => g.rows.map((r) => r.map((cell) => (cell === '✓' ? 'Yes' : cell === '–' ? 'No' : cell))));
  return [
    '# Warmbly pricing',
    '',
    '> Unlimited mailboxes and unlimited warmup on every paid plan, priced by cold emails a day. No per-seat, per-mailbox or per-client fees. 20% off yearly. Free to self-host (Apache 2.0).',
    '',
    `Page: ${SITE}/pricing/ · Prices in US dollars, taxes shown at checkout.`,
    '',
    '## Plans',
    '',
    ...planLines(),
    '',
    '## What each plan includes',
    '',
    `| ${head.join(' | ')} |`,
    `| ${head.map(() => '---').join(' | ')} |`,
    ...rows.map((r) => `| ${r.join(' | ')} |`),
    '',
    '## Add-ons',
    '',
    `- ${addonLines[0]} More at ${SITE}/mailboxes.md`,
    `- ${addonLines[1]} More at ${SITE}/social.md`,
    '- Agency send top-ups: 50,000 sends for $85 on Agency, $60 on Agency Pro.',
    '- Premium pool: a separate warmup pool for established Google and Microsoft mailboxes that meet an inbox rate requirement.',
    '',
    '## Premium pool add-on',
    '',
    ...premiumPoolFacts.map(([k, v]) => `- ${k}: ${v}`),
    '',
    '| Mailbox slots | Monthly | Yearly |',
    '| --- | --- | --- |',
    ...premiumPoolSizes.map((s) => `| ${s.mailboxes} | ${usd(s.monthly)} | ${usd(s.monthly * premiumPoolYearlyMonths)} |`),
    '',
    premiumPoolBusinessRate,
    '',
    premiumPoolNote,
    '',
    '## Questions',
    '',
    ...pricingFaq.flatMap(([q, a]) => [`### ${q}`, '', a, '']),
  ].join('\n');
}

/** /mailboxes.md: the in-app store for domains and mailboxes. */
export function mailboxesMd(): string {
  return [
    '# Buy cold email mailboxes and domains in Warmbly',
    '',
    `> ${mailboxesSummary}`,
    '',
    `Page: ${SITE}/mailboxes/ · Guide: ${DOCS}/guides/buy-mailboxes/`,
    '',
    '## Key facts',
    '',
    ...mailboxFacts.map(([k, v]) => `- **${k}**: ${v}`),
    '',
    '## What happens after you pay',
    '',
    ...setupSteps.map(([k, v], i) => `${i + 1}. **${k}**: ${v}.`),
    '',
    'Registering the domain and publishing its records usually takes a few minutes. Creating the mailboxes at Google or Microsoft can take from a few hours to a couple of days. DMARC starts at `p=none`.',
    '',
    '## A domain you already own',
    '',
    '| Method | What you do | What Warmbly does |',
    '| --- | --- | --- |',
    ...ownDomainMethods.map((m) => `| ${m.title} | ${m.you} | ${m.warmbly} |`),
    '',
    '## Questions',
    '',
    ...mailboxesFaq.flatMap(([q, a]) => [`### ${q}`, '', a, '']),
  ].join('\n');
}

/** /social.md: social accounts, steps and LinkedIn lead search. */
export function socialMd(): string {
  return [
    '# LinkedIn and social outreach in Warmbly',
    '',
    `> ${socialSummary}`,
    '',
    `Page: ${SITE}/social/ · Guide: ${DOCS}/guides/social/`,
    '',
    '## Key facts',
    '',
    ...socialFacts.map(([k, v]) => `- **${k}**: ${v}`),
    '',
    '## Campaign steps',
    '',
    ...socialActions.map(([k, v]) => `- **${k}**: ${v}`),
    '',
    `A campaign can branch on: ${socialBranches.map((b) => b.toLowerCase()).join(', ')}.`,
    '',
    '## Consent on WhatsApp, Telegram and Facebook',
    '',
    '| Basis | Meaning |',
    '| --- | --- |',
    ...consentBases.map(([k, v]) => `| ${k} | ${v} |`),
    '',
    '## Questions',
    '',
    ...socialFaq.flatMap(([q, a]) => [`### ${q}`, '', a, '']),
  ].join('\n');
}

export function faqMd(): string {
  return [
    '# Warmbly FAQ',
    '',
    `Page: ${SITE}/faq/`,
    '',
    ...faqGroups.flatMap((g) => [`## ${g.title}`, '', ...g.items.flatMap(([q, a]) => [`### ${q}`, '', a, ''])]),
  ].join('\n');
}

function tableMd(c: Competitor): string[] {
  return [
    `| | Warmbly | ${c.name} |`,
    '| --- | --- | --- |',
    ...sharedRows(c).map((r) => `| ${ROW_LABELS[r]} | ${warmbly.rows[r]} | ${c.rows[r]} |`),
  ];
}

export function compareMd(c: Competitor): string {
  return [
    `# Warmbly vs ${c.name}`,
    '',
    `> ${verdict(c)}`,
    '',
    `Page: ${SITE}/compare/warmbly-vs-${c.slug}/ · ${c.name} details from its own pages, checked on ${CHECKED_ON}.`,
    '',
    '## Side by side',
    '',
    ...tableMd(c),
    '',
    `## When ${c.name} is the better choice`,
    '',
    ...c.betterFor.map((b) => `- ${b}`),
    '',
    '## When Warmbly is the better choice',
    '',
    ...c.warmblyBetterFor.map((b) => `- ${b}`),
    '',
    '## Questions',
    '',
    ...compareFaq(c).flatMap(([q, a]) => [`### ${q}`, '', a, '']),
    '## Sources',
    '',
    ...c.sources.map((s) => `- [${s.label}](${s.url})`),
  ].join('\n');
}

export function compareIndexMd(): string {
  const tools = [warmbly, ...competitors];
  const rows: [string, keyof (typeof warmbly)['short']][] = [
    ['Paid plans from', 'from'],
    ['Priced by', 'pricedBy'],
    ['Mailboxes', 'mailboxes'],
    ['Warmup', 'warmup'],
    ['Open source', 'openSource'],
  ];
  return [
    '# Cold email software compared',
    '',
    `> Warmbly, Instantly, Smartlead, lemlist, Saleshandy, Woodpecker and MailReach compared on price, mailboxes, warmup and self-hosting. Competitor details from each vendor’s own pages, checked on ${CHECKED_ON}.`,
    '',
    `| | ${tools.map((t) => t.name).join(' | ')} |`,
    `| --- | ${tools.map(() => '---').join(' | ')} |`,
    ...rows.map(([label, key]) => `| ${label} | ${tools.map((t) => t.short[key]).join(' | ')} |`),
    '',
    '## Who each tool suits',
    '',
    '- Warmbly: teams and agencies that want open source, unlimited mailboxes and warmup, and no per-seat or per-client fees.',
    ...competitors.map((c) => `- ${c.name}: ${c.bestFor}`),
    '',
    '## Comparisons',
    '',
    ...competitors.map((c) => `- [Warmbly vs ${c.name}](${SITE}/compare/warmbly-vs-${c.slug}.md)`),
    ...alternativesFor.map((slug) => `- [${competitor(slug).name} alternatives](${SITE}/alternatives/${slug}.md)`),
  ].join('\n');
}

export function alternativesMd(c: Competitor): string {
  const list = alternativesList(c);
  return [
    `# ${c.name} alternatives`,
    '',
    `> The main alternatives to ${c.name}, with what each charges for, includes and suits. Warmbly is listed first because we make it; the rest are in no particular order. Details from each vendor’s own pages, checked on ${CHECKED_ON}.`,
    '',
    `Page: ${SITE}/alternatives/${c.slug}/`,
    '',
    ...list.flatMap((x, i) => [
      `## ${i + 1}. ${x.name}`,
      '',
      x.what,
      '',
      `Best for: ${x.bestFor}`,
      '',
      ...(['pricing', 'mailboxes', 'warmup', 'developers', 'openSource'] as const).flatMap((r) => (x.rows[r] ? [`- ${ROW_LABELS[r]}: ${x.rows[r]}`] : [])),
      '',
    ]),
  ].join('\n');
}

/** A blog post's source, with MDX imports dropped and callouts turned into quotes. */
export function postMd(post: BlogPost): string {
  const body = (post.body ?? '')
    .split('\n')
    .filter((line) => !/^import\s.+from\s/.test(line))
    .join('\n')
    .replace(/<Callout\b[^>]*?title="([^"]*)"[^>]*>([\s\S]*?)<\/Callout>/g, (_, title: string, inner: string) =>
      [`> **${title}**`, '>', ...inner.trim().split('\n').map((l) => (l.trim() ? `> ${l.trim()}` : '>'))].join('\n'),
    )
    .trim();
  const date = (post.data.updatedDate ?? post.data.pubDate).toISOString().slice(0, 10);
  return [
    `# ${post.data.title}`,
    '',
    `> ${post.data.description}`,
    '',
    `Published by ${post.data.author} on ${post.data.pubDate.toISOString().slice(0, 10)}${post.data.updatedDate ? `, updated ${date}` : ''}. ${SITE}/blog/${post.id}/`,
    '',
    body,
  ].join('\n');
}

/** /llms-full.txt: everything an assistant needs about Warmbly, in one file. */
export function llmsFullTxt(posts: BlogPost[]): string {
  const sep = ['', '---', ''];
  return [
    productMd(),
    ...sep,
    pricingMd(),
    ...sep,
    mailboxesMd(),
    ...sep,
    socialMd(),
    ...sep,
    faqMd(),
    ...sep,
    compareIndexMd(),
    ...competitors.flatMap((c) => [...sep, compareMd(c)]),
    ...posts.flatMap((p) => [...sep, postMd(p)]),
  ].join('\n');
}
