import type { MetadataRoute } from 'next';

// Static export writes this to out/robots.txt at build time.
export const dynamic = 'force-static';

export default function robots(): MetadataRoute.Robots {
  return {
    rules: {
      userAgent: '*',
      allow: '/',
      // The /llms.mdx/ markdown mirrors stay crawlable for AI assistants; their
      // X-Robots-Tag noindex (public/_headers) keeps them out of search results.
      disallow: ['/og/'],
    },
    sitemap: 'https://docs.warmbly.com/sitemap.xml',
  };
}
