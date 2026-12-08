import { getPageMarkdown, source } from '@/lib/source';

export const revalidate = false;

const origin = 'https://docs.warmbly.com';

const sections: [string, string][] = [
  ['guides', 'Guides'],
  ['learn', 'Learn'],
  ['api', 'API reference'],
  ['development', 'Self-hosting and development'],
];

// llmstxt.org: a title, a summary, then sections of links to each page's markdown copy.
export async function GET() {
  const pages = source.getPages();
  const lines: string[] = [
    '# Warmbly documentation',
    '',
    '> Warmbly is an open-source (Apache 2.0) cold email and email warmup platform, hosted at warmbly.com or self-hosted. These docs cover the product, deliverability fundamentals, the REST API, MCP server and CLI, and running your own instance. Each link below is the page as markdown; drop `/llms.mdx/docs` and `.mdx` for the HTML page.',
    '',
    `- Everything in one file: ${origin}/llms-full.txt`,
    `- OpenAPI: ${origin}/openapi.json`,
    `- AsyncAPI (realtime events): ${origin}/asyncapi.json`,
    '- MCP server: https://api.warmbly.com/v1/mcp',
    '- Product site for agents: https://warmbly.com/llms.txt',
    '',
  ];
  const line = (page: (typeof pages)[number]) =>
    `- [${page.data.title}](${origin}${getPageMarkdown(page).url})${page.data.description ? `: ${page.data.description}` : ''}`;

  for (const [key, title] of sections) {
    const inSection = pages.filter((page) => page.slugs[0] === key);
    if (inSection.length === 0) continue;
    lines.push(`## ${title}`, '', ...inSection.map(line), '');
  }
  const rest = pages.filter((page) => !sections.some(([key]) => page.slugs[0] === key));
  if (rest.length > 0) lines.push('## Optional', '', ...rest.map(line), '');

  return new Response(lines.join('\n'), { headers: { 'Content-Type': 'text/plain; charset=utf-8' } });
}
