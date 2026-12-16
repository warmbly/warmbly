import { getPublishedPosts } from '../lib/blog';
import { llmsFullTxt, textResponse } from '../lib/agentText';

export async function GET() {
  return textResponse(llmsFullTxt(await getPublishedPosts()), 'text/plain');
}
