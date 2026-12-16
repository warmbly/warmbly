import type { APIContext } from 'astro';
import { compareMd, textResponse } from '../../lib/agentText';
import { competitors, type Competitor } from '../../lib/competitors';

export function getStaticPaths() {
  return competitors.map((c) => ({ params: { slug: `warmbly-vs-${c.slug}` }, props: { c } }));
}

export function GET({ props }: APIContext<{ c: Competitor }>) {
  return textResponse(compareMd(props.c), 'text/markdown');
}
