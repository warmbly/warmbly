import { faqMd, textResponse } from '../lib/agentText';

export function GET() {
  return textResponse(faqMd(), 'text/markdown');
}
