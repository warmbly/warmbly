import { socialMd, textResponse } from '../lib/agentText';

export function GET() {
  return textResponse(socialMd(), 'text/markdown');
}
