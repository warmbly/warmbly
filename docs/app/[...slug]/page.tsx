import { getPageImage, getPageMarkdown, source } from '@/lib/source';
import { DocsBody, DocsDescription, DocsPage, DocsTitle } from 'fumadocs-ui/layouts/notebook/page';
import { notFound } from 'next/navigation';
import { getMDXComponents } from '@/mdx-components';
import type { Metadata } from 'next';
import defaultMdxComponents from 'fumadocs-ui/mdx';
import type { ComponentProps } from 'react';
import { LLMCopyButton, ViewOptions } from '@/components/ai/page-actions';

export default async function Page(props: PageProps<'/[...slug]'>) {
  const params = await props.params;
  const page = source.getPage(params.slug);
  if (!page) notFound();

  const MDX = page.data.body;
  const markdownUrl = getPageMarkdown(page).url;

  return (
    <DocsPage toc={page.data.toc} full={page.data.full}>
      <DocsTitle>{page.data.title}</DocsTitle>
      <DocsDescription className="wd-description mb-1">{page.data.description}</DocsDescription>
      <div className="wd-actions flex flex-row items-center gap-2 pb-4">
        <LLMCopyButton markdownUrl={markdownUrl} />
        <ViewOptions
          markdownUrl={markdownUrl}
          githubUrl={`https://github.com/warmbly/warmbly/blob/main/docs/content/docs/${page.path}`}
        />
      </div>
      <DocsBody>
        <MDX
          components={getMDXComponents({
            a: relativeLink(page),
          })}
        />
      </DocsBody>
    </DocsPage>
  );
}

// Pages link to each other by file (`./mailboxes.mdx`, `../api/endpoints.mdx#anchor`) so the links also work on GitHub.
// fumadocs resolves only `./` hrefs, so `../` ones are anchored to the page's directory first.
function relativeLink(page: NonNullable<ReturnType<typeof source.getPage>>) {
  const Link = defaultMdxComponents.a;
  return function RelativeLink({ href, ...props }: ComponentProps<'a'>) {
    const anchored = href?.startsWith('../') ? `./${href}` : href;
    return <Link href={anchored ? source.resolveHref(anchored, page) : anchored} {...props} />;
  };
}

export async function generateStaticParams() {
  return source.generateParams();
}

export async function generateMetadata(props: PageProps<'/[...slug]'>): Promise<Metadata> {
  const params = await props.params;
  const page = source.getPage(params.slug);
  if (!page) notFound();

  const url = page.url.endsWith('/') ? page.url : `${page.url}/`;

  return {
    title: page.data.title,
    description: page.data.description,
    alternates: { canonical: url, types: { 'text/markdown': getPageMarkdown(page).url } },
    openGraph: {
      url,
      title: page.data.title,
      description: page.data.description,
      images: getPageImage(page).image,
    },
  };
}
