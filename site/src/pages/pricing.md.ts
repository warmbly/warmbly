import { pricingMd, textResponse } from '../lib/agentText';

export function GET() {
  return textResponse(pricingMd(), 'text/markdown');
}
