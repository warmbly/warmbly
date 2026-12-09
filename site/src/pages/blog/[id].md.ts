import type { APIContext } from 'astro';
import { getPublishedPosts, type BlogPost } from '../../lib/blog';
import { postMd, textResponse } from '../../lib/agentText';

export async function getStaticPaths() {
  return (await getPublishedPosts()).map((post) => ({ params: { id: post.id }, props: { post } }));
}

export function GET({ props }: APIContext<{ post: BlogPost }>) {
  return textResponse(postMd(props.post), 'text/markdown');
}
