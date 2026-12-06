import { productMd, textResponse } from '../lib/agentText';

export function GET() {
  return textResponse(productMd(), 'text/markdown');
}
