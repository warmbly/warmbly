import { mailboxesMd, textResponse } from '../lib/agentText';

export function GET() {
  return textResponse(mailboxesMd(), 'text/markdown');
}
