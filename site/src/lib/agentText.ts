// Plain-text and markdown copies of the site for AI assistants and agents:
// /llms.txt (llmstxt.org), /llms-full.txt and a .md twin of the key pages.
// Built from the same modules the HTML pages render, so the two cannot drift.
import { DOCS, SITE, featureList, keyFacts, oneLiner, planLines } from './product';
import { count, matrix, plans, premiumPoolBlock, premiumPoolFacts, premiumPoolSizes, premiumPoolYearlyMonths, pricingFaq, usd } from './plans';
import { faqGroups } from './faq';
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
import type { BlogPost } from './blog';

export function textResponse(body: string, type: 'text/plain' | 'text/markdown') {
  return new Response(body.trimEnd() + '\n', { headers: { 'Content-Type': `${type}; charset=utf-8` } });
}

const pages: [string, string, string][] = [
  ['Pricing', '/pricing/', 'Plans, daily send volumes, agency plans and what each includes'],
  ['Email warmup', '/warmup/', 'How the warmup ramp, pools and health rules work'],
  ['Sending engine', '/sending/', 'Per-mailbox limits, pacing and sending windows'],
  ['Unified inbox', '/inbox/', 'Every mailbox’s replies in one inbox'],
  ['Campaigns', '/campaigns/', 'Multi-step sequences with branching'],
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
    `- [Product summary (markdown)](${SITE}/index.md): What Warmbly does, in one page`,
    `- [Pricing (markdown)](${SITE}/pricing.md): Every plan and price as plain text`,
    `- [FAQ (markdown)](${SITE}/faq.md): The site FAQ as plain text`,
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
    '- From an AI agent: connect the MCP server at `https://api.warmbly.com/v1/mcp`, for example `claude mcp add --transport http warmbly https://api.warmbly.com/v1/mcp`.',
    '- From a terminal: `curl -fsSL https://warmbly.com/cli.sh | sh`, then `warmbly auth login`.',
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
    '- Mailboxes bought in the app: Google Workspace or Microsoft 365, $3 a mailbox a month; domains at cost.',
    '- Social accounts (LinkedIn, Instagram, WhatsApp, Telegram, Facebook): $49 an account a month, $32 on Agency and $19 on Agency Pro.',
    '- Agency send top-ups: 50,000 sends for $85 on Agency, $60 on Agency Pro.',
    '- Premium pool: a separate warmup pool of established Google and Microsoft mailboxes that meet a placement bar, priced by how many of your mailboxes may hold a slot (below).',
    '',
    '## Premium pool add-on',
    '',
    ...premiumPoolFacts.map(([k, v]) => `- ${k}: ${v}`),
    '',
    '| Mailbox slots | Monthly | Yearly |',
    '| --- | --- | --- |',
    ...premiumPoolSizes.map((s) => `| ${count(s.mailboxes)} | ${usd(s.monthly)} | ${usd(s.monthly * premiumPoolYearlyMonths)} |`),
    `| Each ${count(premiumPoolBlock.mailboxes)} more | +${usd(premiumPoolBlock.monthly)} | +${usd(premiumPoolBlock.monthly * premiumPoolYearlyMonths)} |`,
    '',
    'A workspace fills at most 250 slots at a time, or 15% of the slots every workspace together can fill when that is more. The Premium pool does not guarantee where mail lands.',
    '',
    '## Questions',
    '',
    ...pricingFaq.flatMap(([q, a]) => [`### ${q}`, '', a, '']),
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
    faqMd(),
    ...sep,
    compareIndexMd(),
    ...competitors.flatMap((c) => [...sep, compareMd(c)]),
    ...posts.flatMap((p) => [...sep, postMd(p)]),
  ].join('\n');
}
