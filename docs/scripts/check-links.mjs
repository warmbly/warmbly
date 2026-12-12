// Checks the docs' internal links: every relative page link in content/docs names a file that exists,
// and every internal href in the built site (out/, from `pnpm build`) reaches a page and, with a #fragment, an id on it.
// Usage: node scripts/check-links.mjs [--anchors]
import fs from 'node:fs';
import path from 'node:path';

const docsDir = path.resolve(import.meta.dirname, '..');
const content = path.join(docsDir, 'content/docs');
const out = path.join(docsDir, 'out');
const checkAnchors = process.argv.includes('--anchors');
const problems = [];

function walk(dir, ext, list = []) {
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) walk(p, ext, list);
    else if (p.endsWith(ext)) list.push(p);
  }
  return list;
}

// 1. Relative links in the sources point at files that exist.
const relLink = /\]\((\.{1,2}\/[^)\s#]+)(#[^)\s]*)?\)/g;
for (const file of walk(content, '.mdx')) {
  const text = fs.readFileSync(file, 'utf8').replace(/```[\s\S]*?```/g, '');
  for (const [, href] of text.matchAll(relLink)) {
    if (!fs.existsSync(path.resolve(path.dirname(file), href))) {
      problems.push(`${path.relative(docsDir, file)}: ${href} does not exist`);
    }
  }
}

// 2. Internal hrefs in the built site reach a page.
if (!fs.existsSync(out)) {
  problems.push('out/ is missing: run `pnpm build` first');
} else {
  const pages = walk(out, '.html');
  const ids = new Map();
  const idsOf = (file) => {
    if (!ids.has(file)) ids.set(file, new Set([...fs.readFileSync(file, 'utf8').matchAll(/\sid="([^"]+)"/g)].map((m) => m[1])));
    return ids.get(file);
  };
  const resolve = (urlPath) => {
    const p = decodeURIComponent(urlPath);
    for (const cand of [path.join(out, p), path.join(out, p, 'index.html'), path.join(out, `${p}.html`)]) {
      if (fs.existsSync(cand) && fs.statSync(cand).isFile()) return cand;
    }
    return null;
  };
  for (const file of pages) {
    const html = fs.readFileSync(file, 'utf8');
    const from = path.relative(out, file);
    for (const [, href] of html.matchAll(/<a\b[^>]*?\shref="([^"]+)"/g)) {
      if (/^(?:[a-z]+:|\/\/|#)/i.test(href)) continue;
      if (/\.mdx(?:#|$)/.test(href) && !href.startsWith('/llms.mdx/')) {
        problems.push(`${from}: ${href} was not resolved to a page`);
        continue;
      }
      if (!href.startsWith('/')) continue;
      const [urlPath, hash] = href.split('#', 2);
      const target = resolve(urlPath.split('?')[0]);
      if (!target) problems.push(`${from}: ${href} reaches no page`);
      else if (checkAnchors && hash && target.endsWith('.html') && !idsOf(target).has(decodeURIComponent(hash))) {
        problems.push(`${from}: ${href} names no heading on that page`);
      }
    }
  }
}

if (problems.length) {
  console.error([...new Set(problems)].join('\n'));
  console.error(`\n${problems.length} broken internal link(s)`);
  process.exit(1);
}
console.log('docs links: every internal link resolves');
