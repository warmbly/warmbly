/** Who runs a domain's mail, recognised from its MX hosts. */
const mxProviders: [RegExp, string][] = [
  [/(^|\.)(google|googlemail)\.com$/, 'Google (Workspace)'],
  [/(^|\.)(mail\.protection\.outlook\.com|mx\.microsoft)$/, 'Microsoft 365'],
  [/(^|\.)zoho(mail)?\.[a-z.]+$/, 'Zoho Mail'],
  [/(^|\.)messagingengine\.com$/, 'Fastmail'],
  [/(^|\.)protonmail\.ch$/, 'Proton Mail'],
  [/(^|\.)icloud\.com$/, 'iCloud Mail'],
  [/(^|\.)secureserver\.net$/, 'GoDaddy'],
  [/(^|\.)hostinger\.com$/, 'Hostinger'],
  [/(^|\.)titan\.email$/, 'Titan'],
  [/(^|\.)migadu\.com$/, 'Migadu'],
  [/(^|\.)privateemail\.com$/, 'Namecheap Private Email'],
  [/(^|\.)ovh\.(net|com|ca)$/, 'OVHcloud'],
  [/(^|\.)yandex\.(net|ru)$/, 'Yandex'],
  [/(^|\.)pphosted\.com$/, 'Proofpoint'],
  [/(^|\.)mimecast\.(com|co\.za)$/, 'Mimecast'],
  [/(^|\.)barracudanetworks\.com$/, 'Barracuda'],
  [/(^|\.)mx\.cloudflare\.net$/, 'Cloudflare Email Routing'],
  [/(^|\.)amazonaws\.com$/, 'Amazon SES'],
  [/(^|\.)mailgun\.org$/, 'Mailgun'],
  [/(^|\.)improvmx\.com$/, 'ImprovMX'],
];

export const mxProvider = (host: string) => mxProviders.find(([re]) => re.test(host))?.[1];

// Mirrors defaultSelectors and providerSelectors in internal/pkg/dnsauth.
export const commonSelectors = [
  'google', 'selector1', 'selector2', 'default', 'dkim', 'mail', 'email', 'k1', 'k2', 's1', 's2',
  'key1', 'key2', 'smtp', 'x', 'zoho', 'fm1', 'protonmail', 'pm', 'sig1', 'mandrill',
];

const hinted: [string, string[]][] = [
  ['google.com', ['google']],
  ['googlemail.com', ['google']],
  ['outlook.com', ['selector1', 'selector2']],
  ['zoho', ['zoho', 'zmail']],
  ['messagingengine.com', ['fm1', 'fm2', 'fm3', 'mesmtp']],
  ['protonmail.ch', ['protonmail', 'protonmail2', 'protonmail3']],
  ['yandex', ['mail']],
  ['mailgun.org', ['mailo', 'smtp', 'k1', 'mg', 'pic']],
  ['sendgrid.net', ['s1', 's2', 'smtpapi']],
  ['mcsv.net', ['k1', 'k2', 'k3']],
  ['mandrillapp.com', ['mandrill']],
  ['mailjet.com', ['mailjet']],
  ['mtasv.net', ['pm']],
  ['icloud.com', ['sig1']],
  ['migadu.com', ['key1', 'key2', 'key3']],
  ['mxrout', ['x']],
  ['titan.email', ['titan1', 'titan2']],
  ['secureserver.net', ['default', 'dkim']],
  ['zendesk.com', ['zendesk1', 'zendesk2']],
  ['brevo.com', ['mail']],
  ['sendinblue.com', ['mail']],
  ['resend.com', ['resend']],
  ['mailbox.org', ['mbo0001']],
  ['ionos', ['ionos1']],
  ['hostinger', ['hostingermail-a', 'hostingermail-b', 'hostingermail1', 'hostingermail2']],
];

/** Selectors worth trying for a domain, the ones its mail hosts point to first. */
export function selectorsFor(hosts: string[]): string[] {
  const hints = hinted.filter(([part]) => hosts.some((h) => h.includes(part))).flatMap(([, s]) => s);
  return [...new Set([...hints, ...commonSelectors])];
}

/** Mailbox hosts and the include each asks for, all checked to resolve on 22 December 2026. */
export const spfIncludes: { name: string; include: string }[] = [
  { name: 'Google Workspace', include: '_spf.google.com' },
  { name: 'Microsoft 365', include: 'spf.protection.outlook.com' },
  { name: 'Zoho Mail (US)', include: 'zohomail.com' },
  { name: 'Zoho Mail (EU)', include: 'zohomail.eu' },
  { name: 'Fastmail', include: 'spf.messagingengine.com' },
  { name: 'Proton Mail', include: '_spf.protonmail.ch' },
  { name: 'iCloud Mail', include: 'icloud.com' },
  { name: 'GoDaddy', include: 'secureserver.net' },
  { name: 'Hostinger', include: '_spf.mail.hostinger.com' },
  { name: 'Namecheap', include: 'spf.privateemail.com' },
  { name: 'Titan', include: 'spf.titan.email' },
  { name: 'OVHcloud', include: 'mx.ovh.com' },
];
