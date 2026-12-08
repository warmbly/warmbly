import type { APIContext } from 'astro';
import { alternativesMd, textResponse } from '../../lib/agentText';
import { alternativesFor, competitor, type Competitor } from '../../lib/competitors';

export function getStaticPaths() {
  return alternativesFor.map((slug) => ({ params: { slug }, props: { c: competitor(slug) } }));
}

export function GET({ props }: APIContext<{ c: Competitor }>) {
  return textResponse(alternativesMd(props.c), 'text/markdown');
}
