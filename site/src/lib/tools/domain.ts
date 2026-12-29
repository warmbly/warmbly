// The record rules follow internal/pkg/dnsauth, which the product uses for the same checks.
import { LookupError, isIp4, isIp6, sameOrganization, type Lookup } from './dns';
import { mxProvider, selectorsFor } from './providers';
import { plural, worst, type Report, type Row } from './report';

const unavailable = (what: string): Row => ({
  status: 'info',
  unchecked: true,
  title: `${what} could not be checked`,
  detail: 'The DNS lookup did not complete. That says nothing about your record.',
  fix: 'Run the check again in a moment. If it keeps failing, your network may block cloudflare-dns.com.',
});

/** Runs a check, turning a resolver failure into a row that says so. */
async function guarded(what: string, run: () => Promise<Row[]>): Promise<Row[]> {
  try {
    return await run();
  } catch (error) {
    if (error instanceof LookupError) return [unavailable(what)];
    throw error;
  }
}

// ---------------------------------------------------------------- SPF

const SPF_LIMIT = 10;
const MAX_QUERIES = 60;
const isSpf = (txt: string) => /^v=spf1(\s|$)/i.test(txt.trim());

const mechanism = /^([+\-~?]?)(all|include|a|mx|ptr|ip4|ip6|exists)(?::(.+?))?(\/\d+)?(\/\/\d+)?$/i;

export interface SpfTerm {
  raw: string;
  kind: string;
  qualifier: string;
  value: string;
  /** Evaluating this term costs a DNS lookup. */
  costs: boolean;
}

/** Whether a mechanism's value and prefix lengths are ones SPF allows. */
function validTerm(kind: string, value: string, prefix = '', prefix6 = ''): boolean {
  if (kind === 'ip4') return !prefix6 && isIp4(value + prefix);
  if (kind === 'ip6') return !prefix6 && isIp6(value + prefix);
  if (kind === 'a' || kind === 'mx') return Number(prefix.slice(1)) <= 32 && Number(prefix6.slice(2)) <= 128;
  if (prefix || prefix6) return false;
  return kind === 'all' ? !value : kind === 'ptr' || !!value;
}

export function parseSpf(record: string): { terms: SpfTerm[]; invalid: string[] } {
  const terms: SpfTerm[] = [];
  const invalid: string[] = [];
  for (const raw of record.trim().split(/\s+/).slice(1)) {
    const modifier = raw.match(/^([a-z][a-z0-9_.-]*)=(.*)$/i);
    if (modifier) {
      const kind = modifier[1].toLowerCase();
      terms.push({ raw, kind, qualifier: '', value: modifier[2], costs: kind === 'redirect' });
      continue;
    }
    const m = raw.match(mechanism);
    const kind = m?.[2].toLowerCase() ?? '';
    const value = m?.[3] ?? '';
    if (!m || !validTerm(kind, value, m[4], m[5])) {
      invalid.push(raw);
      continue;
    }
    terms.push({ raw, kind, qualifier: m[1] || '+', value, costs: ['include', 'a', 'mx', 'ptr', 'exists'].includes(kind) });
  }
  return { terms, invalid };
}

/** The terms a receiver can reach: nothing after "all" counts, and "all" cancels a redirect. */
function reachable(terms: SpfTerm[]) {
  const all = terms.findIndex((t) => t.kind === 'all');
  return all < 0 ? terms : terms.slice(0, all + 1).filter((t) => t.kind !== 'redirect');
}

interface SpfWalk {
  lookups: number;
  tree: string[];
  broken: string[];
  /** Terms no receiver can read, in this record or an included one. */
  invalid: string[];
  unknown: string[];
  /** Targets that depend on the message being checked. */
  macros: string[];
  queries: number;
}

async function walkSpf(record: string, lookup: Lookup, walk: SpfWalk, path: string[]) {
  const { terms, invalid } = parseSpf(record);
  walk.invalid.push(...invalid.map((raw) => (path.length > 1 ? `${raw}  (in ${path[path.length - 1]})` : raw)));
  for (const term of reachable(terms)) {
    if (!term.costs) continue;
    walk.lookups += 1;
    walk.tree.push(`${'  '.repeat(path.length - 1)}${term.raw}`);
    if (term.kind !== 'include' && term.kind !== 'redirect') continue;
    const target = term.value.toLowerCase().replace(/\.$/, '');
    if (target.includes('%{')) {
      walk.macros.push(term.raw);
      continue;
    }
    if (path.includes(target)) {
      walk.broken.push(`${term.raw} loops back on itself`);
      continue;
    }
    if (++walk.queries > MAX_QUERIES) {
      walk.unknown.push(target);
      continue;
    }
    try {
      const found = (await lookup(target, 'TXT')).records.filter(isSpf);
      if (found.length !== 1) walk.broken.push(`${target} has ${found.length ? 'more than one' : 'no'} SPF record`);
      else await walkSpf(found[0], lookup, walk, [...path, target]);
    } catch (error) {
      if (!(error instanceof LookupError)) throw error;
      walk.unknown.push(target);
    }
  }
}

async function spfRows(domain: string, lookup: Lookup): Promise<Row[]> {
  const records = (await lookup(domain, 'TXT')).records.filter(isSpf);
  if (!records.length) {
    return [{
      status: 'fail',
      title: 'No SPF record',
      detail: `${domain} has no TXT record starting with v=spf1. SPF is not inherited, so a record on a parent domain does not cover it.`,
      fix: 'Publish one TXT record that lists the services allowed to send for this domain.',
      link: { href: '/tools/spf-generator/', label: 'Build an SPF record' },
    }];
  }
  if (records.length > 1) {
    return [{
      status: 'fail',
      title: `${records.length} SPF records, only one is allowed`,
      detail: 'With more than one record SPF returns a permanent error, as if there were none.',
      code: records,
      fix: 'Merge every include and IP into one record and delete the others.',
      link: { href: '/tools/spf-generator/', label: 'Build one record' },
    }];
  }

  const [record] = records;
  const { terms } = parseSpf(record);
  const walk: SpfWalk = { lookups: 0, tree: [], broken: [], invalid: [], unknown: [], macros: [], queries: 0 };
  await walkSpf(record, lookup, walk, [domain]);
  const rows: Row[] = [{ status: 'ok', title: 'One SPF record found', code: [record] }];

  if (walk.invalid.length) {
    rows.push({
      status: 'fail',
      title: 'The record has a syntax error',
      detail: 'Receivers stop at a term they cannot read and return a permanent error.',
      code: walk.invalid,
      fix: 'Correct or remove these terms. A frequent cause is a missing colon, a space inside a term or an impossible IP range. An error in an included record is for that service to fix.',
    });
  }

  const tree = walk.tree.length ? walk.tree : undefined;
  const partial = walk.unknown.length + walk.macros.length > 0;
  const gaps = [
    walk.unknown.length && `${walk.unknown.join(', ')} could not be followed. Run the check again.`,
    walk.macros.length && `${walk.macros.join(', ')} changes with each message, so it cannot be followed here.`,
    'The real count may be higher.',
  ].filter(Boolean).join(' ');
  if (walk.lookups > SPF_LIMIT) {
    rows.push({
      status: 'fail',
      title: `${partial ? 'At least ' : ''}${walk.lookups} DNS lookups, over the limit of ${SPF_LIMIT}`,
      detail: 'A receiver that has to go past the tenth lookup returns a permanent error, and SPF fails for that message.',
      code: tree,
      fix: 'Remove includes for services you no longer use, or move a sending service to its own subdomain.',
    });
  } else {
    rows.push({
      unchecked: partial,
      status: partial ? 'info' : walk.lookups >= SPF_LIMIT - 1 ? 'warn' : 'ok',
      title: `${partial ? 'At least ' : ''}${walk.lookups} of ${SPF_LIMIT} DNS lookups used`,
      detail: partial
        ? gaps
        : walk.lookups >= SPF_LIMIT - 1
          ? 'It works today, but one more service could push it over the limit.'
          : 'Includes, a, mx, ptr, exists and redirect each cost a lookup, counted through every nested include.',
      code: tree,
    });
  }

  if (walk.broken.length) {
    rows.push({
      status: 'fail',
      title: 'An include does not resolve',
      detail: `${walk.broken.join('. ')}. That makes the whole record a permanent error, so SPF fails for every message.`,
      fix: 'Fix the name, or remove the include if you no longer use the service.',
    });
  }

  const all = terms.find((t) => t.kind === 'all');
  if (all) {
    const meaning = {
      '-': ['ok', 'Ends in -all', 'Servers that are not listed fail SPF.'],
      '~': ['ok', 'Ends in ~all', 'Servers that are not listed soft-fail. This is the ending Google recommends, and DMARC counts a soft fail as a fail.'],
      '?': ['warn', 'Ends in ?all', 'Unlisted servers get a neutral result, so the record protects nothing.'],
      '+': ['fail', 'Ends in +all', 'Every server on the internet is allowed to send as this domain.'],
    }[all.qualifier] as [Row['status'], string, string];
    rows.push({
      status: meaning[0],
      title: meaning[1],
      detail: meaning[2],
      fix: meaning[0] === 'ok' ? undefined : 'Change the ending to ~all or -all.',
    });
    if (terms.some((t) => t.kind === 'redirect')) {
      rows.push({ status: 'warn', title: 'The redirect is ignored', detail: 'A record that contains "all" never uses its redirect.', fix: 'Keep one or the other.' });
    }
    if (terms.indexOf(all) < terms.findLastIndex((t) => !['redirect', 'exp'].includes(t.kind))) {
      rows.push({ status: 'warn', title: 'Terms after "all" are ignored', detail: 'Receivers stop at "all".', fix: 'Move "all" to the end of the record.' });
    }
  } else if (!terms.some((t) => t.kind === 'redirect')) {
    rows.push({ status: 'warn', title: 'No "all" at the end', detail: 'Servers that are not listed get a neutral result.', fix: 'End the record with ~all or -all.' });
  }

  if (terms.some((t) => t.kind === 'ptr')) {
    rows.push({ status: 'warn', title: 'Uses ptr', detail: 'The SPF standard says not to use ptr. It is slow, and some receivers skip it.', fix: 'Replace it with the IP ranges or the include your provider gives you.' });
  }
  return rows;
}

// ---------------------------------------------------------------- DKIM

export function parseTags(record: string): Map<string, string> {
  const tags = new Map<string, string>();
  for (const part of record.split(';')) {
    const at = part.indexOf('=');
    if (at > 0) tags.set(part.slice(0, at).trim().toLowerCase(), part.slice(at + 1).trim());
  }
  return tags;
}

const isDkim = (tags: Map<string, string>) => tags.has('p') && (tags.get('v')?.toUpperCase() === 'DKIM1' || tags.has('k'));

/** RSA key length in bits, or undefined when the browser cannot read the key. */
async function rsaBits(p: string): Promise<number | undefined> {
  try {
    const der = Uint8Array.from(atob(p.replace(/\s+/g, '')), (c) => c.charCodeAt(0));
    const key = await crypto.subtle.importKey('spki', der, { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, true, ['verify']);
    return (key.algorithm as RsaHashedKeyAlgorithm).modulusLength;
  } catch {
    return undefined;
  }
}

async function dkimKeyRow(selector: string, record: string): Promise<Row> {
  const tags = parseTags(record);
  const p = tags.get('p') ?? '';
  const name = `Selector "${selector}"`;
  if (!p) return { status: 'warn', title: `${name}: key revoked`, detail: 'The record is there with an empty p= tag, which tells receivers to reject this key.', code: [record], fix: 'If your mail should be signed with it, turn DKIM signing on again at your mail provider.' };
  const type = (tags.get('k') || 'rsa').toLowerCase();
  const testing = (tags.get('t') ?? '').split(':').some((f) => f.trim().toLowerCase() === 'y');
  if (type !== 'rsa') {
    return {
      status: 'info',
      title: `${name}: ${type} key`,
      detail: 'Not every receiver can check this key type yet, so keep an RSA key published next to it.',
      code: [record],
    };
  }
  const bits = await rsaBits(p);
  if (bits === undefined) {
    return { status: 'warn', title: `${name}: key could not be read`, detail: 'A key is published, but it is not valid RSA key data. It may have been cut off when it was pasted.', code: [record], fix: 'Copy the record from your mail provider again, in full.' };
  }
  const size = `${name}: ${bits}-bit RSA key`;
  if (bits < 1024) return { status: 'fail', title: size, detail: 'Gmail requires at least 1024 bits, so it does not accept this signature.', code: [record], fix: 'Generate a 2048-bit key at your mail provider.' };
  if (testing) return { status: 'warn', title: `${size}, in test mode`, detail: 'The t=y flag tells receivers to treat signed mail as if it were unsigned.', code: [record], fix: 'Remove t=y once signing works.' };
  if (bits < 2048) return { status: 'warn', title: size, detail: 'It meets the 1024-bit minimum. Google recommends 2048 bits.', code: [record], fix: 'Move to a 2048-bit key when your provider offers one.' };
  return { status: 'ok', title: size, code: [record] };
}

/** Published keys, trying one named selector or the usual ones. */
async function dkimRows(domain: string, lookup: Lookup, selector?: string): Promise<Row[]> {
  let candidates = selector ? [selector] : [];
  if (!selector) {
    const [mx, txt] = await Promise.allSettled([lookup(domain, 'MX'), lookup(domain, 'TXT')]);
    const hosts = [mx, txt].flatMap((r) => (r.status === 'fulfilled' ? r.value.records : []));
    candidates = selectorsFor(hosts.map((h) => h.toLowerCase()));
  }
  const answers = await Promise.allSettled(candidates.map((s) => lookup(`${s}._domainkey.${domain}`, 'TXT')));
  const failed = answers.filter((a) => a.status === 'rejected').length;
  const rows: Row[] = [];
  for (const [i, answer] of answers.entries()) {
    if (answer.status === 'rejected') continue;
    // A selector someone names may hold a bare p= key; a guessed one has to say it is DKIM.
    const record = answer.value.records.map(parseTags).findIndex((tags) => isDkim(tags) || (!!selector && tags.has('p')));
    if (record >= 0) rows.push(await dkimKeyRow(candidates[i], answer.value.records[record]));
  }
  if (rows.length) return rows;
  if (failed === answers.length || (selector && failed)) return [unavailable('DKIM')];
  if (selector) {
    return [{
      status: 'fail',
      title: `No key at selector "${selector}"`,
      detail: `${selector}._domainkey.${domain} has no DKIM key.`,
      fix: 'Check the selector: it is the s= value in the DKIM-Signature header of a message you sent. If it is right, publish the record your mail provider gives you.',
      link: { href: '/tools/email-header-analyzer/', label: 'Find it in your headers' },
    }];
  }
  return [{
    status: 'warn',
    title: 'No DKIM key found with common selectors',
    detail: `We tried ${candidates.length - failed} usual selectors. DNS cannot list them all, so a key under another name may still be there.`,
    fix: 'Send yourself a message, open its headers and look for s= in the DKIM-Signature line. That is your selector.',
    link: { href: '/tools/dkim-checker/', label: 'Check a selector' },
  }];
}

// ---------------------------------------------------------------- DMARC

const isDmarc = (txt: string) => /^v\s*=\s*DMARC1\s*(;|$)/i.test(txt.trim());
const policies = ['none', 'quarantine', 'reject'];

/** The DMARC record covering a domain, its own or the nearest parent's. */
async function findDmarc(domain: string, lookup: Lookup): Promise<{ at: string; records: string[] } | null> {
  const labels = domain.split('.');
  for (let i = 0; i <= labels.length - 2 && i < 8; i++) {
    const at = labels.slice(i).join('.');
    const records = (await lookup(`_dmarc.${at}`, 'TXT')).records.filter(isDmarc);
    // psd=y marks a registry's record, not an organization's.
    if (records.length && (i === 0 || parseTags(records[0]).get('psd')?.toLowerCase() !== 'y')) return { at, records };
  }
  return null;
}

async function dmarcRows(domain: string, lookup: Lookup): Promise<Row[]> {
  const found = await findDmarc(domain, lookup);
  if (!found) {
    return [{
      status: 'fail',
      title: 'No DMARC record',
      detail: `Nothing is published at _dmarc.${domain} or on a parent domain. Gmail and Yahoo require DMARC from bulk senders.`,
      fix: 'Start with p=none and a report address, then tighten it once your real mail passes.',
      link: { href: '/tools/dmarc-generator/', label: 'Build a DMARC record' },
    }];
  }
  if (found.records.length > 1) {
    return [{ status: 'fail', title: `${found.records.length} DMARC records, only one is allowed`, detail: 'Receivers ignore DMARC for a domain with more than one record.', code: found.records, fix: 'Delete all but one.' }];
  }

  const [record] = found.records;
  const tags = parseTags(record);
  const inherited = found.at !== domain;
  const own = tags.get('p')?.toLowerCase();
  const policy = (inherited ? tags.get('sp')?.toLowerCase() : undefined) ?? own;
  const rows: Row[] = [{
    status: 'ok',
    title: inherited ? `Covered by the record on ${found.at}` : 'DMARC record found',
    detail: inherited ? `${domain} has no record of its own, so it follows its parent domain.` : undefined,
    code: [record],
  }];

  // p= is required even where sp= is the policy that applies.
  if (!own || !policy || !policies.includes(own) || !policies.includes(policy)) {
    rows.push({ status: 'fail', title: 'The policy is missing or invalid', detail: 'p= is required, and p= and sp= have to be none, quarantine or reject.', fix: 'Set p=none to start.' });
  } else if (policy === 'none') {
    rows.push({
      status: 'info',
      title: 'Policy: none (monitor only)',
      detail: 'This meets the Gmail and Yahoo requirement. Mail that fails is still delivered, so it does not stop anyone forging your domain.',
      fix: 'Once reports show your own mail passing, move to p=quarantine, then p=reject.',
    });
  } else {
    rows.push({
      status: 'ok',
      title: `Policy: ${policy}`,
      detail: policy === 'reject' ? 'Mail that fails DMARC is asked to be refused.' : 'Mail that fails DMARC is asked to go to spam.',
    });
  }

  const pct = Number(tags.get('pct') ?? 100);
  if (pct < 100) rows.push({ status: 'warn', title: `Applies to ${pct}% of failing mail`, detail: 'pct was meant for a gradual rollout, and receivers support it unevenly.', fix: 'Remove pct when the rollout is done.' });

  const rua = (tags.get('rua') ?? '').split(',').map((u) => u.trim()).filter(Boolean);
  const mailboxes = rua.flatMap((u) => u.match(/^mailto:([^!]+@([^!]+))/i)?.slice(1, 3).join(' ') ?? []);
  if (!rua.length) {
    rows.push({ status: 'warn', title: 'No reports requested', detail: 'Without rua= nobody tells you which servers send as your domain, or whether your own mail passes.', fix: 'Add rua=mailto: with an address you read, or a DMARC report service.' });
  } else if (mailboxes.length < rua.length) {
    rows.push({ status: 'warn', title: 'A report address is not usable', detail: 'Each rua address has to start with mailto:.', code: rua, fix: 'Write it as rua=mailto:dmarc@yourdomain.com.' });
  } else {
    const refused: string[] = [];
    const unknown: string[] = [];
    for (const [, host] of mailboxes.map((m) => m.split(' '))) {
      if (sameOrganization(host, found.at)) continue;
      const consent = await lookup(`${found.at}._report._dmarc.${host}`, 'TXT').catch(() => null);
      if (!consent) unknown.push(host);
      else if (!consent.records.some((r) => /^v=DMARC1/i.test(r.trim()))) refused.push(host);
    }
    rows.push(refused.length
      ? { status: 'warn', title: 'Reports to another domain are not authorized', detail: `${refused.join(', ')} has not published the record that lets it receive reports for ${found.at}, so most receivers will not send them.`, fix: `Ask that domain to add a TXT record at ${found.at}._report._dmarc.${refused[0]} with the value v=DMARC1` }
      : unknown.length
        ? { status: 'info', unchecked: true, title: 'Report permission could not be checked', detail: `The lookup that shows whether ${unknown.join(', ')} accepts reports for ${found.at} did not complete.`, code: rua, fix: 'Run the check again in a moment.' }
        : { status: 'ok', title: 'Aggregate reports are on', code: rua });
  }

  const strict = [['adkim', 'DKIM'], ['aspf', 'SPF']].filter(([tag]) => tags.get(tag)?.toLowerCase() === 's').map(([, name]) => name);
  rows.push(strict.length
    ? { status: 'info', title: `Strict alignment for ${strict.join(' and ')}`, detail: 'The signing or bounce domain has to match the From domain exactly. A subdomain does not count.' }
    : { status: 'ok', title: 'Relaxed alignment', detail: 'A subdomain of your domain counts as a match, which is the usual setting.' });
  return rows;
}

// ---------------------------------------------------------------- MX

async function mxRows(domain: string, lookup: Lookup): Promise<Row[]> {
  const answer = await lookup(domain, 'MX');
  const hosts = answer.records
    .map((r) => r.trim().split(/\s+/))
    .map(([priority, host = '']) => ({ priority: Number(priority), host: host.toLowerCase().replace(/\.$/, '') }))
    .sort((a, b) => a.priority - b.priority);

  if (hosts.length === 1 && !hosts[0].host) return [{ status: 'fail', title: 'This domain says it accepts no mail', detail: 'It publishes a null MX record, so replies and bounces cannot be delivered to it.', code: ['0 .'] }];
  if (!hosts.length) {
    const address = (await lookup(domain, 'A')).records.length > 0;
    return [{
      status: 'fail',
      title: 'No MX records',
      detail: address
        ? 'Senders fall back to the server at the domain’s own address, which is usually a website that does not take mail.'
        : 'Nothing is set up to receive mail for this domain.',
      fix: 'Add the MX records your mailbox provider gives you. A domain that sends has to be able to take replies.',
    }];
  }

  const dead: string[] = [];
  await Promise.all(hosts.slice(0, 10).map(async ({ host }) => {
    const [v4, v6] = await Promise.all([lookup(host, 'A').catch(() => null), lookup(host, 'AAAA').catch(() => null)]);
    if (v4 && v6 && !v4.records.length && !v6.records.length) dead.push(host);
  }));
  const names = [...new Set(hosts.map((h) => mxProvider(h.host)).filter(Boolean))];
  const rows: Row[] = [{
    status: 'ok',
    title: names.length ? `Mail is handled by ${names.join(' and ')}` : plural(hosts.length, 'mail server'),
    detail: hosts.length > 1 ? 'Senders try the lowest number first.' : undefined,
    facts: hosts.map((h) => [String(h.priority), h.host]),
  }];
  if (dead.length) rows.push({ status: 'fail', title: 'A mail server has no address', detail: 'Mail sent to it is delayed or lost.', code: dead, fix: 'Correct the host name or remove that MX record.' });
  if (hosts.some((h) => /^[\d.]+$/.test(h.host))) rows.push({ status: 'fail', title: 'An MX record points to an IP address', detail: 'MX records have to hold a host name.', fix: 'Point the MX at a name that has an A record.' });
  return rows;
}

// ---------------------------------------------------------------- Reports

export type DomainCheck = 'domain' | 'spf' | 'dkim' | 'dmarc' | 'mx';

const labels = { spf: 'SPF', dkim: 'DKIM', dmarc: 'DMARC', mx: 'MX' } as const;
const runners: Record<keyof typeof labels, (domain: string, lookup: Lookup, selector?: string) => Promise<Row[]>> = {
  spf: spfRows, dkim: dkimRows, dmarc: dmarcRows, mx: mxRows,
};

function single(kind: keyof typeof labels, domain: string, rows: Row[]): Report {
  const status = worst(rows);
  const name = labels[kind];
  const problems = rows.filter((r) => r.status === 'fail').length;
  const gap = rows.some((r) => r.unchecked);
  const unfinished = rows.length === 1 && gap;
  const headline = unfinished
    ? `${name} could not be checked`
    : status === 'fail' ? `${name} needs fixing` : gap ? `${name} is only partly checked` : status === 'warn' ? `${name} could be better` : `${name} looks right`;
  return {
    status,
    headline,
    summary: unfinished ? domain : `${domain} · ${problems ? plural(problems, 'problem') : gap ? 'part of it could not be checked' : status === 'warn' ? 'nothing broken, something to improve' : 'no problems found'}`,
    rows,
  };
}

/** One row per record for the overview, led by its most serious finding, with the rest underneath. */
function overview(kind: keyof typeof labels, rows: Row[]): Row {
  // One good key is enough to sign with, so an older one next to it is not the headline.
  const good = kind === 'dkim' ? rows.find((r) => r.status === 'ok') : undefined;
  const status = good ? 'ok' : worst(rows);
  const lead = good ?? rows.find((r) => r.status === status)!;
  return {
    ...lead,
    status,
    unchecked: rows.some((r) => r.unchecked),
    title: lead.title.startsWith(labels[kind]) ? lead.title : `${labels[kind]}: ${lead.title}`,
    code: kind === 'dkim' ? lead.code : rows[0].code,
    link: status === 'fail' || kind === 'dkim' ? lead.link : undefined,
    more: rows.length > 1 ? { label: `All ${labels[kind]} findings`, rows } : undefined,
  };
}

const missing = (domain: string): Report => ({
  status: 'fail',
  headline: 'This domain does not exist in DNS',
  summary: domain,
  rows: [{ status: 'fail', title: 'No records at all', detail: `Nothing is published for ${domain}, so there is nothing to check.`, fix: 'Check the spelling. A domain registered today can take a while to appear.' }],
});

export async function checkDomain(kind: DomainCheck, domain: string, lookup: Lookup, selector?: string): Promise<Report> {
  // A resolver failure here is reported by the check itself.
  const answer = await lookup(domain, 'TXT').catch(() => null);
  if (answer && !answer.exists) return missing(domain);
  if (kind !== 'domain') {
    const rows = await guarded(labels[kind], () => runners[kind](domain, lookup, selector));
    return single(kind, domain, rows);
  }
  const kinds = ['spf', 'dkim', 'dmarc', 'mx'] as const;
  const results = await Promise.all(kinds.map((k) => guarded(labels[k], () => runners[k](domain, lookup))));
  const rows = results.map((r, i) => overview(kinds[i], r));
  const status = worst(rows);
  const bad = rows.filter((r) => r.status === 'fail').length;
  const soft = rows.filter((r) => r.status === 'warn').length;
  return {
    status,
    headline: bad ? `${plural(bad, 'record')} to fix before you send` : rows.some((r) => r.unchecked) ? 'Some of this could not be checked' : soft ? 'Set up, with something to look at' : status === 'info' ? 'Nothing broken' : 'The records look right',
    summary: `${domain} · SPF, DKIM, DMARC and MX`,
    rows,
  };
}
