import { compareIndexMd, textResponse } from '../lib/agentText';

export function GET() {
  return textResponse(compareIndexMd(), 'text/markdown');
}
