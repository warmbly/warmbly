import { getPublishedPosts } from '../lib/blog';
import { llmsTxt, textResponse } from '../lib/agentText';

export async function GET() {
  return textResponse(llmsTxt(await getPublishedPosts()), 'text/plain');
}
