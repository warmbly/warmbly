import { sameOrganization } from './dns';
import { parseTags } from './domain';
import { worst, type Report, type Row } from './report';

type Header = [name: string, value: string];

const marker = /^(received|return-path|delivered-to|dkim-signature|authentication-results|arc-seal|message-id|mime-version):/im;

/** The header block of a pasted message, with folded lines joined. */
export function parseHeaders(raw: string): Header[] {
  const blocks = raw.replace(/\r\n?/g, '\n').split(/\n[ \t]*\n/);
  const block = blocks.find((b) => marker.test(b)) ?? blocks[0];
  const headers: Header[] = [];
  for (const line of block.split('\n')) {
    const start = line.match(/^([!-9;-~]+):[ \t]*(.*)$/);
    if (start) headers.push([start[1].toLowerCase(), start[2]]);
    else if (/^[ \t]/.test(line) && headers.length) headers[headers.length - 1][1] += ` ${line.trim()}`;
  }
  return headers;
}

/** The address in a header value, without the display name, which can hold an address of its own. */
function mailbox(value: string): string {
  const bare = value.replace(/"(?:[^"\\]|\\.)*"/g, ' ').replace(/\([^()]*\)/g, ' ');
  return bare.match(/<([^<>]*@[^<>]*)>/)?.[1] ?? bare;
}
const domainOf = (value = '') => mailbox(value).match(/@([a-z0-9.-]+\.[a-z0-9-]+)/i)?.[1].toLowerCase().replace(/\.$/, '');
const domainTag = (value = '') => (value.includes('@') ? domainOf(value) : value.trim().toLowerCase().replace(/\.$/, '')) || undefined;

interface AuthResult {
  method: string;
  result: string;
  domain?: string;
}

function authResults(value: string): AuthResult[] {
  // Comments can hold anything, so they go before the results are read.
  const clean = value.replace(/\([^()]*\)/g, ' ');
  return clean.split(';').flatMap((part) => {
    const m = part.match(/\b(spf|dkim|dmarc)\s*=\s*([a-z]+)/i);
    if (!m) return [];
    const from = part.match(/\b(?:smtp\.mailfrom|header\.d|header\.i|header\.from)\s*=\s*"?([^\s;"]+)/i)?.[1];
    return [{ method: m[1].toLowerCase(), result: m[2].toLowerCase(), domain: domainTag(from) }];
  });
}

export const duration = (seconds: number) =>
  seconds < 60 ? `${seconds}s` : seconds < 3600 ? `${Math.floor(seconds / 60)}m ${seconds % 60}s` : `${Math.floor(seconds / 3600)}h ${Math.floor((seconds % 3600) / 60)}m`;

const verdict = (result: string): Row['status'] => (result === 'pass' ? 'ok' : ['none', 'neutral', 'temperror'].includes(result) ? 'warn' : 'fail');

/** Null when the paste holds no email headers. */
export function analyzeHeaders(raw: string): Report | null {
  const headers = parseHeaders(raw);
  const all = (name: string) => headers.filter(([n]) => n === name).map(([, v]) => v);
  const first = (name: string) => all(name)[0];
  if (!headers.some(([n]) => ['received', 'from', 'message-id', 'dkim-signature', 'authentication-results'].includes(n))) return null;

  const from = domainOf(first('from'));
  const rows: Row[] = [];

  // The receiving server adds its results on top, so the first header is the one to trust.
  const own = first('authentication-results');
  const stamped = own ?? first('arc-authentication-results');
  const results = stamped ? authResults(stamped) : [];
  const spf = results.find((r) => r.method === 'spf');
  const dkims = results.filter((r) => r.method === 'dkim');
  const dmarc = results.find((r) => r.method === 'dmarc');

  if (!results.length) {
    rows.push({ status: 'info', title: 'No authentication results', detail: 'The receiving server adds these. Copy the headers from the recipient’s inbox, not from your Sent folder.' });
  }

  if (results.length && !own) {
    rows.push({ status: 'info', title: 'Results come from a forwarding server', detail: 'The final receiving server left none, so these are what an earlier server reported.' });
  }

  const match = (domain?: string) => (!domain || !from ? undefined : sameOrganization(domain, from));
  if (spf) {
    const aligned = match(spf.domain);
    rows.push({
      status: spf.result === 'pass' && aligned === false ? 'info' : verdict(spf.result),
      title: `SPF: ${spf.result}${aligned === false ? ', for another domain' : ''}`,
      detail: aligned === false
        ? `The bounce address uses ${spf.domain} and the From address uses ${from}, so SPF cannot satisfy DMARC here. DKIM can.`
        : spf.domain && `Checked for ${spf.domain}.`,
      fix: verdict(spf.result) === 'ok' ? undefined : 'Check that the service that sent this message is listed in the SPF record.',
      link: verdict(spf.result) === 'ok' ? undefined : { href: '/tools/spf-checker/', label: 'Check the SPF record' },
    });
  }
  const dkim = dkims.find((d) => d.result === 'pass' && match(d.domain)) ?? dkims.find((d) => d.result === 'pass') ?? dkims[0];
  if (dkim) {
    const aligned = match(dkim.domain);
    rows.push({
      status: dkim.result === 'pass' && aligned === false ? 'warn' : verdict(dkim.result),
      title: `DKIM: ${dkim.result}${aligned === false ? ', signed by another domain' : ''}`,
      detail: aligned === false
        ? `Signed by ${dkim.domain}, while the From address uses ${from}.`
        : dkim.domain && `Signed by ${dkim.domain}.`,
      fix: aligned === false ? 'Turn on DKIM signing for your own domain at the service that sent this.' : verdict(dkim.result) === 'ok' ? undefined : 'The message was changed on the way, or the published key does not match the one that signed it.',
      link: verdict(dkim.result) === 'ok' ? undefined : { href: '/tools/dkim-checker/', label: 'Check the DKIM key' },
    });
  }
  if (dmarc) {
    rows.push({
      status: verdict(dmarc.result),
      title: `DMARC: ${dmarc.result}`,
      detail: dmarc.result === 'pass' ? 'SPF or DKIM passed for the same domain as the From address.' : dmarc.result === 'none' ? 'The From domain publishes no DMARC record.' : 'Neither SPF nor DKIM passed for the From domain.',
      link: dmarc.result === 'pass' ? undefined : { href: '/tools/dmarc-checker/', label: 'Check the DMARC record' },
    });
  }

  const signatures = all('dkim-signature').map(parseTags).filter((t) => t.get('s') && t.get('d'));
  if (signatures.length) {
    rows.push({ status: 'info', title: 'DKIM selectors', detail: 'Use these in the DKIM checker.', facts: signatures.map((t) => [t.get('s')!, t.get('d')!]) });
  }

  const antispam = first('x-forefront-antispam-report') ?? '';
  const scl = Number(antispam.match(/\bSCL:(-?\d+)/i)?.[1] ?? first('x-ms-exchange-organization-scl') ?? NaN);
  if (!Number.isNaN(scl)) {
    rows.push({
      status: scl >= 5 ? 'fail' : 'ok',
      title: `Microsoft spam confidence level: ${scl}`,
      detail: scl >= 5 ? 'Microsoft marked this message as spam. Levels from 5 up go to Junk by default.' : scl < 0 ? 'Filtering was skipped, usually because the sender is on an allow list.' : 'Microsoft did not treat this message as spam.',
    });
  }
  const spamStatus = first('x-spam-status');
  if (spamStatus) {
    const spam = /^yes/i.test(spamStatus);
    rows.push({ status: spam ? 'fail' : 'ok', title: `SpamAssassin: ${spam ? 'spam' : 'not spam'}`, code: [spamStatus.slice(0, 600)] });
  }

  const unsubscribe = first('list-unsubscribe');
  const oneClick = /one-click/i.test(first('list-unsubscribe-post') ?? '');
  rows.push(unsubscribe
    ? { status: oneClick ? 'ok' : 'info', title: oneClick ? 'One-click unsubscribe is present' : 'Unsubscribe header without one-click', detail: oneClick ? undefined : 'Gmail and Yahoo ask bulk senders for List-Unsubscribe-Post as well.' }
    : { status: 'info', title: 'No unsubscribe header', detail: 'Gmail and Yahoo require one-click unsubscribe on marketing mail from bulk senders. A one-to-one email does not need it.' });

  const stamps = all('received').map((value) => {
    const host = value.match(/\bby\s+([^\s;()]+)/i)?.[1] ?? value.match(/\bfrom\s+([^\s;()]+)/i)?.[1] ?? 'unknown server';
    return { host, at: Date.parse(value.slice(value.lastIndexOf(';') + 1).replace(/\([^()]*\)/g, ' ').trim()) };
  }).reverse();
  if (stamps.length) {
    const gaps = stamps.map((s, i) => (i ? Math.round((s.at - stamps[i - 1].at) / 1000) : 0));
    const total = Math.round((stamps[stamps.length - 1].at - stamps[0].at) / 1000);
    const slow = total > 300;
    rows.push({
      status: slow ? 'warn' : 'info',
      title: Number.isNaN(total) ? `Passed through ${stamps.length} servers` : `Delivered in ${duration(Math.max(0, total))} through ${stamps.length} ${stamps.length === 1 ? 'server' : 'servers'}`,
      detail: slow ? 'Look for the largest gap. A long wait at the receiving side is often greylisting or rate limiting.' : 'First server at the top. Small gaps can be clock differences.',
      facts: stamps.map((s, i) => [i === 0 ? 'Sent' : Number.isNaN(gaps[i]) ? 'No time' : `+${duration(Math.max(0, gaps[i]))}`, s.host]),
    });
  }

  const details = (['from', 'return-path', 'reply-to', 'subject', 'date', 'message-id'] as const).flatMap((n): [string, string][] => {
    const value = first(n);
    return value ? [[n.replace(/(^|-)[a-z]/g, (c) => c.toUpperCase()).replace('Id', 'ID'), value]] : [];
  });
  rows.push({ status: 'info', title: 'Message details', facts: details });

  const status = worst(rows.filter((r) => r.status !== 'info'));
  return {
    status: results.length ? status : 'info',
    headline: !results.length
      ? 'Headers read, but not from a receiving server'
      : status === 'fail' ? 'Something failed on this message' : status === 'warn' ? 'Delivered, with something to fix' : 'Authentication passed',
    summary: [from && `From ${from}`, `${headers.length} headers`].filter(Boolean).join(' · '),
    rows,
  };
}
