import { parseDomain, registeredDomain, sameOrganization } from './dns';

export interface Built {
  host: string;
  value: string;
  notes: string[];
  /** Entries that were left out because they are not valid. */
  errors: string[];
}

const ip4 = /^(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\/(?:3[0-2]|[12]?\d))?$/;

function isIp6(value: string): boolean {
  const [address, prefix] = value.split('/');
  if (!address.includes(':') || (prefix !== undefined && !(/^\d{1,3}$/.test(prefix) && Number(prefix) <= 128))) return false;
  try {
    return !!new URL(`http://[${address}]`).hostname;
  } catch {
    return false;
  }
}

const list = (text: string) => text.split(/[\s,;]+/).filter(Boolean);

/** An include target may start with an underscore label, which a mail domain cannot. */
function includeName(raw: string): string | null {
  const name = raw.toLowerCase().replace(/^include:/, '').replace(/\.$/, '');
  return parseDomain(name.replace(/(^|\.)_/g, '$1')) && /^[a-z0-9._-]+$/.test(name) ? name : null;
}

export function buildSpf(options: { includes: string[]; extra: string; ips: string; mx: boolean; ending: '~all' | '-all' }): Built {
  const errors: string[] = [];
  const includes = new Set(options.includes);
  for (const raw of list(options.extra)) {
    const name = includeName(raw);
    if (name) includes.add(name);
    else errors.push(`"${raw}" is not a domain name`);
  }
  const ips = new Set<string>();
  for (const raw of list(options.ips)) {
    const value = raw.replace(/^ip[46]:/i, '');
    if (ip4.test(value)) ips.add(`ip4:${value}`);
    else if (isIp6(value)) ips.add(`ip6:${value}`);
    else errors.push(`"${raw}" is not an IP address or range`);
  }
  const terms = [...(options.mx ? ['mx'] : []), ...ips, ...[...includes].map((i) => `include:${i}`)];
  const value = ['v=spf1', ...terms, options.ending].join(' ');
  const direct = includes.size + (options.mx ? 1 : 0);
  const notes: string[] = [];
  if (!terms.length) notes.push('Nothing is allowed to send yet. Published as it is, this record says the domain sends no mail.');
  if (direct) notes.push(`Uses at least ${direct} of the 10 DNS lookups SPF allows. Includes can nest more, so run the SPF checker after you publish.`);
  if (value.length > 255) notes.push('Longer than 255 characters. Most DNS hosts split it into quoted parts for you; some ask you to do it.');
  return { host: '@', value, notes, errors };
}

export function buildDmarc(options: { domain: string; policy: string; subdomains: string; rua: string; strictDkim: boolean; strictSpf: boolean }): Built {
  const errors: string[] = [];
  const notes: string[] = [];
  const domain = options.domain.trim() ? parseDomain(options.domain) : null;
  if (options.domain.trim() && !domain) errors.push('Enter the domain as it appears after the @ in your address');

  const addresses: string[] = [];
  for (const raw of list(options.rua)) {
    const address = raw.replace(/^mailto:/i, '');
    if (/^[^\s@,!;]+@[^\s@]+$/.test(address) && parseDomain(address)) addresses.push(address);
    else errors.push(`"${raw}" is not an email address`);
  }
  const tags = [
    'v=DMARC1',
    `p=${options.policy}`,
    options.subdomains && options.subdomains !== options.policy && `sp=${options.subdomains}`,
    addresses.length && `rua=${addresses.map((a) => `mailto:${a}`).join(',')}`,
    options.strictDkim && 'adkim=s',
    options.strictSpf && 'aspf=s',
  ].filter(Boolean);

  if (options.policy !== 'none') notes.push('Only publish this once reports show that all your own mail passes. Mail that fails can be lost.');
  if (!addresses.length) notes.push('Add a report address, or you will not see who sends as your domain.');
  if (domain) {
    for (const host of new Set(addresses.map((a) => parseDomain(a)!))) {
      if (!sameOrganization(host, domain)) notes.push(`${host} has to accept these reports. Add a TXT record there named ${domain}._report._dmarc with the value v=DMARC1`);
    }
  }
  // DNS hosts add the registered domain themselves, so only a subdomain's own part is shown.
  const sub = domain ? domain.slice(0, -registeredDomain(domain).length - 1) : '';
  return { host: sub ? `_dmarc.${sub}` : '_dmarc', value: tags.join('; '), notes, errors };
}

const fold = (name: string) =>
  name.trim().toLowerCase()
    .replace(/ß/g, 'ss').replace(/æ/g, 'ae').replace(/ø/g, 'o').replace(/ł/g, 'l').replace(/đ/g, 'd')
    .normalize('NFD').replace(/\p{M}/gu, '').replace(/[^a-z0-9-]/g, '');

/** Address patterns companies use, the common ones first. Empty when a part is missing. */
export function permutations(first: string, last: string, domainInput: string): string[] {
  const f = fold(first);
  const l = fold(last);
  const domain = parseDomain(domainInput);
  if (!f || !domain) return [];
  const locals = l
    ? [
        `${f}.${l}`, f, `${f[0]}${l}`, `${f}${l}`, `${f}${l[0]}`, `${f[0]}.${l}`, `${f}_${l}`, `${f}.${l[0]}`,
        l, `${l}.${f}`, `${l}${f[0]}`, `${l}${f}`, `${f}-${l}`, `${l}_${f}`, `${f[0]}_${l}`, `${f[0]}${l[0]}`, `${l}.${f[0]}`, `${f[0]}-${l}`,
      ]
    : [f];
  return [...new Set(locals)].map((local) => `${local}@${domain}`);
}
