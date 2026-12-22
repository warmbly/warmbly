// DNS lookups made by the visitor's own browser over HTTPS. No Warmbly server is involved.
export const RESOLVER = 'https://cloudflare-dns.com/dns-query';

const TYPES = { A: 1, MX: 15, TXT: 16, AAAA: 28 } as const;
export type RecordType = keyof typeof TYPES;

/** The resolver could not answer. That says nothing about the record itself. */
export class LookupError extends Error {}

export interface Answer {
  /** False when the name does not exist at all. */
  exists: boolean;
  records: string[];
}
export type Lookup = (name: string, type: RecordType) => Promise<Answer>;

/** Joins the quoted chunks a TXT record over 255 bytes is split into. */
export function txtValue(data: string): string {
  const chunks = data.match(/"(?:[^"\\]|\\.)*"/gs);
  const text = chunks ? chunks.map((c) => c.slice(1, -1)).join('') : data;
  return text.replace(/\\(\d{3})/g, (_, n) => String.fromCharCode(Number(n))).replace(/\\(.)/g, '$1');
}

async function query(name: string, type: RecordType): Promise<Answer> {
  let body: { Status: number; Answer?: { type: number; data: string }[] };
  try {
    const res = await fetch(`${RESOLVER}?name=${encodeURIComponent(name)}&type=${type}`, {
      headers: { accept: 'application/dns-json' },
      credentials: 'omit',
      referrerPolicy: 'no-referrer',
      signal: AbortSignal.timeout(8000),
    });
    if (!res.ok) throw new Error();
    body = await res.json();
  } catch {
    throw new LookupError();
  }
  // 0 is an answer, 3 is NXDOMAIN; anything else is the resolver failing.
  if (body.Status !== 0 && body.Status !== 3) throw new LookupError();
  const records = (body.Answer ?? []).filter((a) => a.type === TYPES[type]).map((a) => a.data);
  return { exists: body.Status === 0, records: type === 'TXT' ? records.map(txtValue) : records };
}

/** A lookup that asks for each name once, for the length of one check. */
export function newLookup(): Lookup {
  const seen = new Map<string, Promise<Answer>>();
  return (name, type) => {
    const key = `${type} ${name}`;
    const hit = seen.get(key) ?? query(name, type);
    seen.set(key, hit);
    return hit;
  };
}

const reserved = /(^|\.)(test|example|invalid|localhost|local|home\.arpa)$/;

/** The mail domain in whatever was pasted: a domain, an address or a URL. Null when there is none. */
export function parseDomain(input: string): string | null {
  const text = input.trim().replace(/^[a-z][a-z0-9+.-]*:\/\//i, '').replace(/[/?#].*$/s, '');
  const host = text.slice(text.lastIndexOf('@') + 1).replace(/:\d+$/, '').replace(/\.$/, '');
  if (!host || /\s/.test(host)) return null;
  let ascii: string;
  try {
    ascii = new URL(`http://${host}`).hostname.replace(/^www\.(?=.+\.)/, '');
  } catch {
    return null;
  }
  const labels = ascii.split('.');
  if (labels.length < 2 || ascii.length > 253 || /^\d+$/.test(labels[labels.length - 1])) return null;
  if (!labels.every((l) => /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/.test(l))) return null;
  return reserved.test(ascii) ? null : ascii;
}

const secondLevel = new Set(['ac', 'co', 'com', 'edu', 'gov', 'net', 'or', 'org']);

/** The registered domain, close enough to compare two hosts without the public suffix list. */
export function registeredDomain(host: string): string {
  const labels = host.toLowerCase().split('.');
  const suffix = labels[labels.length - 1]?.length === 2 && secondLevel.has(labels[labels.length - 2]) ? 3 : 2;
  return labels.slice(-suffix).join('.');
}

export const sameOrganization = (a: string, b: string) => registeredDomain(a) === registeredDomain(b);
