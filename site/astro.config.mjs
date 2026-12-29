// @ts-check
import { defineConfig } from 'astro/config';
import tailwindcss from '@tailwindcss/vite';
import sitemap from '@astrojs/sitemap';
import mdx from '@astrojs/mdx';
import contentSecurityPolicyHeaders from './scripts/content-security-policy.mjs';
import { readdirSync, readFileSync } from 'node:fs';

// Each post's updatedDate (else pubDate), so the sitemap's lastmod is real and only set where we know it.
const blogDir = new URL('./src/content/blog/', import.meta.url);
const blogDates = new Map(
  readdirSync(blogDir)
    .filter((file) => /\.mdx?$/.test(file))
    .flatMap((file) => {
      const frontmatter = readFileSync(new URL(file, blogDir), 'utf8').match(/^---\r?\n([\s\S]*?)\r?\n---/)?.[1] ?? '';
      /** @param {string} name */
      const field = (name) => frontmatter.match(new RegExp(`^${name}:\\s*['"]?(.+?)['"]?\\s*$`, 'm'))?.[1];
      const date = new Date(field('updatedDate') ?? field('pubDate') ?? NaN);
      return Number.isNaN(date.getTime()) ? [] : [[file.replace(/\.mdx?$/, ''), date.toISOString()]];
    }),
);

// https://astro.build/config
export default defineConfig({
  site: 'https://warmbly.com',
  integrations: [
    contentSecurityPolicyHeaders(),
    mdx(),
    sitemap({
      // The 404 page is noindex and should never appear in the sitemap.
      filter: (page) => !page.includes('/404'),
      serialize(item) {
        const slug = item.url.match(/\/blog\/([^/]+)\/$/)?.[1];
        const lastmod = slug && blogDates.get(slug);
        if (lastmod) item.lastmod = lastmod;
        return item;
      },
    }),
  ],
  vite: {
    plugins: [tailwindcss()],
    server: {
      // Allow Tailscale MagicDNS names when `make site PUBLIC_HOST=…` exposes
      // the dev server with --host. IPs + localhost are always allowed.
      allowedHosts: ['.ts.net'],
    },
  },
});
