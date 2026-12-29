import { docs } from 'fumadocs-mdx:collections/server';
import { type InferPageType, loader } from 'fumadocs-core/source';

// See https://fumadocs.dev/docs/headless/source-api for more info
export const source = loader({
  baseUrl: '/',
  source: docs.toFumadocsSource(),
});

const sections = [
  { slug: 'guides', label: 'Guides', color: '#0867ca' },
  { slug: 'learn', label: 'Learn', color: '#00786f' },
  { slug: 'api', label: 'API reference', color: '#6941cb' },
  { slug: 'development', label: 'Development', color: '#ba4618' },
];

export function getPageImage(page: InferPageType<typeof source>) {
  const segments = [...page.slugs, 'image.png'];
  const section = sections.find((item) => item.slug === page.slugs[0]) ?? sections[0];
  const { title } = page.data;

  return {
    segments,
    title,
    section,
    image: {
      url: `/og/docs/${segments.join('/')}`,
      width: 1200,
      height: 630,
      type: 'image/png',
      alt: `${title} | Warmbly Docs · ${section.label}`,
    },
  };
}

// Raw-Markdown mirror of a page; the `.mdx` last segment makes the export emit real files.
export function getPageMarkdown(page: InferPageType<typeof source>) {
  const slugs = page.slugs.length > 0 ? page.slugs : ['index'];
  const segments = [...slugs.slice(0, -1), `${slugs.at(-1)}.mdx`];

  return {
    segments,
    url: `/llms.mdx/docs/${segments.join('/')}`,
  };
}

export async function getLLMText(page: InferPageType<typeof source>) {
  const processed = await page.data.getText('processed');

  const url = `https://docs.warmbly.com${page.url.endsWith('/') ? page.url : `${page.url}/`}`;

  return `# ${page.data.title}

Source: ${url}

${absoluteLinks(processed, page)}`;
}

// The Markdown mirror is read away from the site, so links to other pages become absolute docs URLs.
function absoluteLinks(text: string, page: InferPageType<typeof source>) {
  return text.replace(/\]\((\.{1,2}\/[^)\s]+?\.mdx(?:#[^)\s]*)?)\)/g, (match, href: string) => {
    const resolved = source.resolveHref(href.startsWith('../') ? `./${href}` : href, page);
    return resolved.startsWith('/') ? `](https://docs.warmbly.com${resolved.replace(/^([^#]*?)\/?(#|$)/, '$1/$2')})` : match;
  });
}
