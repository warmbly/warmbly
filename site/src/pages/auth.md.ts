import { authMd, textResponse } from '../lib/agentText';

export function GET() {
  return textResponse(authMd(), 'text/markdown');
}
