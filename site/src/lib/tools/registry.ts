import { triggerPhrases, triggerWords } from './content';

/** Section text may carry links; everything here is written by us, never user input. */
export interface Section {
  title: string;
  text: string[];
  list?: string[];
  /** Short terms shown as chips. */
  terms?: string[];
}

export interface Tool {
  slug: string;
  name: string;
  icon: string;
  group: 'write' | 'domain' | 'plan';
  /** One line for the hub, the nav and llms.txt. */
  blurb: string;
  /** Page title and meta description. */
  title: string;
  description: string;
  heading: string;
  intro: string;
  photo: string;
  privacy: string;
  sections: Section[];
  faq: [string, string][];
  related: string[];
  cta: { title: string; description: string; label: string; href: string };
}

export const groups: { id: Tool['group']; lead: string; title: string }[] = [
  { id: 'domain', lead: 'Your domain.', title: 'Check the records mailbox providers look at.' },
  { id: 'write', lead: 'Your email.', title: 'Read a draft or a delivered message the way a filter does.' },
  { id: 'plan', lead: 'Your plan.', title: 'Size the setup before you buy it.' },
];

const browser = 'Runs in your browser';
const dns = 'Your browser asks public DNS';
const handbook = 'https://docs.warmbly.com/learn/spf-dkim-dmarc/';

const placement = {
  title: 'See where your email really lands.',
  description: 'Connect a mailbox and run a placement test. Warmbly shows which folder your message reached at Gmail, Outlook and Yahoo.',
  label: 'See placement tests',
  href: '/deliverability/',
};
const domains = {
  title: 'Skip the DNS work.',
  description: 'Buy a domain and Google or Microsoft mailboxes in Warmbly. SPF, DKIM and DMARC are set up for you, and warmup is on from the start.',
  label: 'See mailboxes and domains',
  href: '/mailboxes/',
};
const warmup = {
  title: 'Records are in place. Now build a reputation.',
  description: 'Warmbly starts a mailbox at 10 warmup emails a day and raises it slowly, so providers see steady mail before your first campaign.',
  label: 'See how warmup works',
  href: '/warmup/',
};

export const tools: Tool[] = [
  {
    slug: 'domain-checker',
    name: 'Email domain checker',
    icon: 'globe',
    group: 'domain',
    blurb: 'SPF, DKIM, DMARC and MX for a domain in one check.',
    title: 'Email Domain Checker: SPF, DKIM, DMARC and MX',
    description: 'Check SPF, DKIM, DMARC and MX for any domain in one go. Free, no signup. See what is wrong and what to change before you send.',
    heading: 'Is your domain ready to send email?',
    intro: 'Type a domain and see its SPF, DKIM, DMARC and MX records, what is wrong with them and how to fix it.',
    photo: 'sheer-sky',
    privacy: dns,
    sections: [
      {
        title: 'What the four records do',
        text: ['Mailbox providers use DNS to decide whether a message really comes from the domain in its From address. A missing record is one of the few deliverability problems you can fix in ten minutes.'],
        list: [
          '<strong>SPF</strong> lists the servers allowed to send for the domain.',
          '<strong>DKIM</strong> publishes the key that proves a message was signed by the domain and not changed on the way.',
          '<strong>DMARC</strong> says what to do when both fail, and asks receivers to send you reports.',
          '<strong>MX</strong> says where replies and bounces go. A sending domain that cannot receive mail looks wrong and loses your replies.',
        ],
      },
      {
        title: 'What Gmail, Yahoo and Outlook ask for',
        text: [
          'Gmail wants SPF or DKIM from every sender. Bulk senders, which Google counts from around 5,000 messages a day to personal Gmail accounts, need SPF, DKIM and DMARC, with the From domain matching at least one of the first two. Yahoo asks for the same, and Outlook.com has required all three from high-volume senders since May 2025.',
          'Cold email rarely reaches those volumes from one domain. Set up all three anyway: it costs nothing, and unauthenticated mail starts with a disadvantage. Our post on <a href="/blog/reading-the-bulk-sender-rules/">reading the bulk sender rules</a> goes through each requirement.',
        ],
      },
    ],
    faq: [
      ['Does a clean result mean my email will reach the inbox?', 'No. It means providers can tell the mail is yours. Where it lands still depends on your reputation, your list and what you write.'],
      ['Why does it say no DKIM key was found when I set one up?', 'DKIM keys live under a selector name, and DNS has no way to list them. We try the usual names. If yours is different, look for s= in the DKIM-Signature header of a message you sent and enter it in the DKIM checker.'],
      ['I just changed a record. Why do I see the old one?', 'DNS answers are cached for the time set on the record, often an hour. Wait for that to pass and check again.'],
      ['Do you store the domains I check?', 'No. Your browser asks Cloudflare’s public DNS service directly, and the domain never reaches a Warmbly server.'],
    ],
    related: ['spf-checker', 'dkim-checker', 'dmarc-checker', 'email-header-analyzer'],
    cta: domains,
  },
  {
    slug: 'spf-checker',
    name: 'SPF checker',
    icon: 'shield',
    group: 'domain',
    blurb: 'Find syntax errors, duplicate records and the 10-lookup limit.',
    title: 'SPF Checker: Validate a Record and Count Lookups',
    description: 'Look up any domain’s SPF record, count its DNS lookups through every include, and find errors that make SPF fail. Free, no signup.',
    heading: 'SPF record checker',
    intro: 'Look up a domain’s SPF record, count its DNS lookups through every nested include and find what would make it fail.',
    photo: 'lake-mist',
    privacy: dns,
    sections: [
      {
        title: 'The 10-lookup limit',
        text: [
          'A receiver may make at most ten DNS lookups while it reads your SPF record. Past that it stops with a permanent error, and SPF fails for the message. Every <code>include</code>, <code>a</code>, <code>mx</code>, <code>ptr</code>, <code>exists</code> and <code>redirect</code> costs one, and so does each one inside the records you include. <code>ip4</code> and <code>ip6</code> cost nothing.',
          'Most domains go over by collecting services: a mailbox provider, a newsletter tool, a help desk, a CRM. Start by removing the ones you no longer use. If you still need them all, move one to its own subdomain, which gets a record and a limit of its own.',
        ],
      },
      {
        title: 'Errors that break SPF completely',
        text: ['These make a receiver treat the record as unusable, however good the rest of it is:'],
        list: [
          'Two TXT records that both start with <code>v=spf1</code>. This usually happens when a new service says “add this record” and the old one stays.',
          'An include that points at a name with no SPF record.',
          'A typo in a term, such as a space after a colon.',
          'More than ten lookups.',
        ],
      },
      {
        title: 'SPF checks an address your reader never sees',
        text: [`SPF is tested against the bounce address, not the From address. A message can pass SPF for your sending service’s domain and still fail DMARC, because the two domains differ. That is called alignment, and we explain it in <a href="/blog/spf-dkim-dmarc-alignment-cold-email/">SPF, DKIM and DMARC alignment</a>.`],
      },
    ],
    faq: [
      ['Should my record end in ~all or -all?', 'Both are fine. ~all marks mail from unlisted servers as suspicious, -all asks for it to be refused. Google recommends ~all. If you have a DMARC policy, that decides what happens in the end.'],
      ['Does a subdomain use the SPF record of the main domain?', 'No. SPF is not inherited. If you send from mail.yourcompany.com, that name needs a record of its own.'],
      ['What is SPF flattening?', 'Replacing includes with the IP addresses behind them, to save lookups. It works until the service changes its addresses, and then your mail fails without warning. Remove unused includes first.'],
      ['Can I have two SPF records?', 'No. One domain gets one record. Put every include and IP address into it.'],
    ],
    related: ['spf-generator', 'dkim-checker', 'dmarc-checker', 'domain-checker'],
    cta: domains,
  },
  {
    slug: 'dkim-checker',
    name: 'DKIM checker',
    icon: 'key',
    group: 'domain',
    blurb: 'Look up a selector, or let us try the common ones.',
    title: 'DKIM Checker: Look Up a Selector and Key Size',
    description: 'Check a domain’s DKIM key by selector, or try the common selectors automatically. See key size, test mode and revoked keys. Free.',
    heading: 'DKIM record checker',
    intro: 'Look up the DKIM key behind a selector and see whether it is valid and long enough. No selector? We try the common ones.',
    photo: 'sheer-lavender',
    privacy: dns,
    sections: [
      {
        title: 'How to find your selector',
        text: ['A selector is the name a key is published under, so one domain can have several. To find yours:'],
        list: [
          'Send a message from the mailbox to another one you own.',
          'Open it there and view the original message or its headers.',
          'Find the line that starts with <code>DKIM-Signature</code>. The value after <code>s=</code> is the selector, and <code>d=</code> is the domain that signed.',
          'Or paste the whole thing into our <a href="/tools/email-header-analyzer/">header analyzer</a>, which picks them out.',
        ],
      },
      {
        title: 'Common selectors',
        text: ['Google Workspace uses <code>google</code> unless you change it. Microsoft 365 uses <code>selector1</code> and <code>selector2</code>. SendGrid uses <code>s1</code> and <code>s2</code>, Mailchimp <code>k1</code> to <code>k3</code>, Fastmail <code>fm1</code> to <code>fm3</code>, and Proton Mail <code>protonmail</code> to <code>protonmail3</code>. Amazon SES makes up random ones, so nobody can guess them.'],
      },
      {
        title: 'Signing is off until you turn it on',
        text: [
          'Publishing the key is half the job. In Google Workspace you also have to press Start authentication in the admin console, and in Microsoft 365 you have to enable signing for the custom domain. Until then your mail goes out unsigned, or signed by the provider’s domain, which does not count for DMARC.',
          'To check the signature itself, send a message and look for <code>dkim=pass</code> with your own domain in the <a href="/tools/email-header-analyzer/">headers</a>.',
        ],
      },
    ],
    faq: [
      ['Is a 1024-bit key good enough?', 'It works: Gmail requires at least 1024 bits. Google recommends 2048, so use that for any new key.'],
      ['Why is my key split into two strings?', 'One string in a TXT record holds up to 255 characters, and a 2048-bit key is longer. Receivers join the parts, and so does this checker. A missing or extra character at the join is a common cause of an unreadable key.'],
      ['Can I have more than one DKIM key?', 'Yes. Each service that sends for you can have its own selector, and old and new keys can overlap while you replace one.'],
      ['What does a revoked key mean?', 'The record is still there, but its p= value is empty. The owner is telling receivers not to accept that key any more.'],
    ],
    related: ['email-header-analyzer', 'spf-checker', 'dmarc-checker', 'domain-checker'],
    cta: domains,
  },
  {
    slug: 'dmarc-checker',
    name: 'DMARC checker',
    icon: 'lock',
    group: 'domain',
    blurb: 'Read a policy tag by tag, including report authorization.',
    title: 'DMARC Checker: Look Up and Explain a Record',
    description: 'Look up a DMARC record and get every tag explained: policy, reports, alignment and inheritance from the parent domain. Free, no signup.',
    heading: 'DMARC record checker',
    intro: 'Look up the DMARC policy that covers a domain and see in plain words what it does, whether reports arrive and what to change.',
    photo: 'sheer-peach',
    privacy: dns,
    sections: [
      {
        title: 'What the three policies do',
        text: ['A message passes DMARC when SPF or DKIM passes for the same domain as the From address. When neither does, your policy tells the receiver what you would like to happen:'],
        list: [
          '<code>p=none</code>: deliver as usual and report. It meets the Gmail and Yahoo rule but stops nobody.',
          '<code>p=quarantine</code>: treat the message as suspicious, which usually means spam.',
          '<code>p=reject</code>: refuse the message.',
        ],
      },
      {
        title: 'Move from none to reject without losing mail',
        text: [
          'Publish <code>p=none</code> with a report address and leave it for a few weeks. The reports list every server that sends as your domain. Fix the ones that are yours and fail, often an invoicing tool or a website form. When everything that is yours passes, go to quarantine, wait again, then reject.',
          `Our guide to <a href="${handbook}">SPF, DKIM and DMARC</a> has the full order of work.`,
        ],
      },
      {
        title: 'Why your reports may never arrive',
        text: ['When the report address is on another domain, that domain has to agree by publishing a small record of its own. Without it most receivers send nothing, and nothing tells you. This checker looks for that record.'],
      },
    ],
    faq: [
      ['Does a subdomain need its own DMARC record?', 'Usually not. A subdomain without one follows the parent domain: its sp= value if there is one, otherwise p=.'],
      ['Is p=none enough for cold email?', 'It meets the current Gmail and Yahoo requirement. A stricter policy protects your name from forgery, but do not expect it to move your own mail from spam to the inbox.'],
      ['What is relaxed alignment?', 'With relaxed alignment, mail.yourcompany.com counts as a match for yourcompany.com. Strict alignment needs the exact same name. Relaxed is the default and right for almost everyone.'],
      ['What are the XML files I receive?', 'Aggregate reports. Each lists the servers that sent mail as your domain that day and whether it passed. A DMARC report service turns them into something readable.'],
    ],
    related: ['dmarc-generator', 'spf-checker', 'dkim-checker', 'domain-checker'],
    cta: domains,
  },
  {
    slug: 'mx-lookup',
    name: 'MX lookup',
    icon: 'inbox',
    group: 'domain',
    blurb: 'See which servers receive a domain’s mail, and who runs them.',
    title: 'MX Lookup: Find a Domain’s Mail Servers',
    description: 'Look up MX records for any domain, in priority order, and see which provider handles its mail. Free, no signup.',
    heading: 'MX record lookup',
    intro: 'See which servers receive mail for a domain, in what order, and which provider runs them.',
    photo: 'frost-blue',
    privacy: dns,
    sections: [
      {
        title: 'How to read the result',
        text: [
          'Each MX record has a number and a host name. Senders try the lowest number first and move up when it does not answer. Equal numbers share the load.',
          'The host name usually gives away the provider: <code>google.com</code> for Google Workspace, <code>mail.protection.outlook.com</code> for Microsoft 365. Larger companies often put a filter such as Proofpoint or Mimecast in front, and then you see the filter and not the mailbox behind it.',
        ],
      },
      {
        title: 'Useful before a campaign',
        text: [
          'Look up a few of the companies on your list. A domain with no MX record usually cannot take your email: senders fall back to its website’s server, which rarely accepts mail. One with a null MX record accepts none at all. A security gateway filters more strictly than plain Gmail or Outlook, and it opens links to scan them, which inflates your click numbers.',
          'Check your own sending domains as well. They need MX records so that replies can reach you.',
        ],
      },
    ],
    faq: [
      ['What happens when a domain has no MX records?', 'Senders fall back to the server at the domain’s own address, which is normally a website. Mail gets through only if that server also runs a mail service, so in practice it usually bounces.'],
      ['What is a null MX record?', 'A single record that says “0 .”. The owner is stating that the domain accepts no email at all.'],
      ['Does an MX record prove that an address exists?', 'No. It shows that the domain can receive mail. Whether a particular person has a mailbox there is a separate question.'],
      ['How long does an MX change take?', 'As long as the old record may be cached, often up to an hour and sometimes a day. Keep the old mailboxes open until it has passed.'],
    ],
    related: ['domain-checker', 'spf-checker', 'email-permutator', 'email-header-analyzer'],
    cta: domains,
  },
  {
    slug: 'spf-generator',
    name: 'SPF generator',
    icon: 'list',
    group: 'domain',
    blurb: 'Pick your mailbox provider and copy a valid record.',
    title: 'SPF Record Generator for Google and Microsoft',
    description: 'Build a valid SPF record: pick your mailbox provider, add other senders and copy the TXT record. Free, no signup.',
    heading: 'SPF record generator',
    intro: 'Pick who sends mail for your domain and copy one valid SPF record.',
    photo: 'sheer-blue',
    privacy: browser,
    sections: [
      {
        title: 'Before you add it',
        text: ['Check for a record you already have. A domain can have only one, so a second one breaks both. If the <a href="/tools/spf-checker/">SPF checker</a> finds one, add the new parts to it and leave the rest as it is.'],
      },
      {
        title: 'Where the record goes',
        text: ['Open the DNS settings where your domain is managed, which is often the company you bought it from or Cloudflare. Then:'],
        list: [
          'Add a record of type <strong>TXT</strong>. The old SPF record type is no longer used.',
          'For the name, enter <code>@</code>, or leave it empty if your DNS host asks for that. For a subdomain, enter its first part, such as <code>mail</code>.',
          'Paste the value without extra quotes, save it, and check it an hour later.',
        ],
      },
      {
        title: 'What to leave out',
        text: ['Only list services that use your domain in the bounce address. Many sending services use a subdomain of their own for that and ask you for CNAME records. Adding their include to your main record does nothing except use up lookups. If their setup page does not ask for an SPF change, do not make one.'],
      },
    ],
    faq: [
      ['What is the SPF record for Google Workspace?', 'If Google is the only service that sends for you: v=spf1 include:_spf.google.com ~all'],
      ['What is the SPF record for Microsoft 365?', 'If Microsoft is the only service that sends for you: v=spf1 include:spf.protection.outlook.com ~all. Microsoft’s own setup page shows it with -all, which works too.'],
      ['Do I need an SPF record on a domain that sends no mail?', 'It helps against forgery. Publish v=spf1 -all, which says that no server may send for it.'],
      ['Do I need to add Warmbly to my SPF record?', 'No. Warmbly sends through your own mailbox, so your mailbox provider is the server that recipients see.'],
    ],
    related: ['spf-checker', 'dmarc-generator', 'dkim-checker', 'domain-checker'],
    cta: warmup,
  },
  {
    slug: 'dmarc-generator',
    name: 'DMARC generator',
    icon: 'code',
    group: 'domain',
    blurb: 'Choose a policy and a report address, then copy the record.',
    title: 'DMARC Record Generator: Build Yours in a Minute',
    description: 'Build a DMARC record: choose a policy, add a report address and copy the TXT record. Free, with advice on when to tighten it.',
    heading: 'DMARC record generator',
    intro: 'Choose what happens to mail that fails, say where reports should go and copy the record.',
    photo: 'sheer-cream',
    privacy: browser,
    sections: [
      {
        title: 'Start with none, on purpose',
        text: ['A strict policy applies to your own mail too. If an invoicing tool or a contact form sends as your domain without SPF or DKIM, <code>p=reject</code> makes those messages disappear. Begin with <code>p=none</code>, read the reports for a few weeks and fix what is yours before you tighten it.'],
      },
      {
        title: 'Where the record goes',
        text: ['Add a TXT record with the name <code>_dmarc</code>, not on the domain itself. Many DNS hosts add the domain for you, so entering the full name would give you <code>_dmarc.yourcompany.com.yourcompany.com</code>. If the <a href="/tools/dmarc-checker/">DMARC checker</a> finds nothing after an hour, look for that first.'],
      },
      {
        title: 'SPF and DKIM come first',
        text: ['DMARC only judges the results of the other two. Set up <a href="/tools/spf-generator/">SPF</a> and turn on DKIM signing at your mailbox provider before you publish a policy.'],
      },
    ],
    faq: [
      ['What does a basic DMARC record look like?', 'v=DMARC1; p=none; rua=mailto:dmarc@yourcompany.com, with your own address in it. It goes in a TXT record named _dmarc.'],
      ['Do I need a report address?', 'The record is valid without one, but you would have no way of knowing whether your own mail passes. That makes it risky to tighten the policy later.'],
      ['Can reports go to an address on another domain?', 'Yes, if that domain publishes a record that allows it. Enter your domain above and the generator tells you which record it needs. DMARC report services normally do this for you.'],
      ['Should I add ruf for failure reports?', 'It is optional, and most large providers, Gmail among them, do not send them. The aggregate reports from rua are the ones you will use.'],
    ],
    related: ['dmarc-checker', 'spf-generator', 'dkim-checker', 'domain-checker'],
    cta: warmup,
  },
  {
    slug: 'spam-checker',
    name: 'Email spam checker',
    icon: 'flag',
    group: 'write',
    blurb: 'Score a draft for spam words, links and formatting.',
    title: 'Email Spam Checker: Score Your Draft Free',
    description: 'Paste a draft and get a score with every spam trigger word, link and formatting problem marked by line. Free, and nothing is uploaded.',
    heading: 'Would your email read as spam?',
    intro: 'Paste a draft and see the trigger words, links and formatting that make it look like an advert, line by line.',
    photo: 'sheer-sky',
    privacy: 'Your draft stays in your browser',
    sections: [
      {
        title: 'What the score can and cannot tell you',
        text: [
          'The score reads your wording. It uses the same rules as the check in Warmbly’s campaign editor, and it is good at catching a draft that has drifted into advert language.',
          'It cannot predict the inbox. Gmail and Outlook weigh who is sending far more than single words: your domain’s records, how your earlier mail was received and how many people marked it as spam. A perfect draft from a damaged domain still goes to spam. Check the <a href="/tools/domain-checker/">domain</a> as well.',
        ],
      },
      {
        title: 'Spam trigger words we look for',
        text: ['One of these in a normal sentence is no problem. Several in a short email make it read like bulk mail. The checker takes off points for each different one:'],
        terms: [...triggerWords, ...triggerPhrases.filter((p) => p !== 'risk-free')],
      },
      {
        title: 'What helps a cold email more than swapping words',
        text: ['Rewording is the easy part. These matter more:'],
        list: [
          'Write to people who have a reason to care. Complaints hurt more than any word.',
          'Leave links and images out of the first message, or keep it to one link.',
          'Keep it short, with one question the reader can answer in a line.',
          'Send a modest number from each mailbox, spread through the day. See <a href="/blog/how-many-cold-emails-per-day-per-mailbox/">how many cold emails you can send per day</a>.',
        ],
      },
    ],
    faq: [
      ['Is my email uploaded anywhere?', 'No. The check runs in your browser. Your draft is not sent to us, stored or included in our analytics.'],
      ['What is a good score?', 'Aim for 90 or more. What matters is the list under it: fix what is marked and ignore the last few points if the sentence is honest and clear.'],
      ['Why is a word like “free” a problem?', 'On its own it is not. Filters learned that messages full of such words tend to be unwanted, so together they add up. “Are you free on Tuesday?” costs a few points here and is a fine sentence to send.'],
      ['Can I test whether my email lands in the inbox?', 'Not from the text alone. That needs a real message sent from your mailbox to test inboxes. Warmbly’s placement tests do that for a mailbox you connect.'],
    ],
    related: ['subject-line-tester', 'domain-checker', 'email-header-analyzer', 'mailbox-calculator'],
    cta: placement,
  },
  {
    slug: 'subject-line-tester',
    name: 'Subject line tester',
    icon: 'mail',
    group: 'write',
    blurb: 'Preview a subject on phone and desktop and catch problems.',
    title: 'Subject Line Tester for Cold Email',
    description: 'Test an email subject line: see it on phone and desktop, check length, spam words and fake reply prefixes. Free, no signup.',
    heading: 'Test your subject line',
    intro: 'See how a subject looks in an inbox, on a phone and on a computer, and catch what makes it read like marketing.',
    photo: 'paint-aqua',
    privacy: browser,
    sections: [
      {
        title: 'What works for a cold email',
        text: ['The subject has one job: to look like it came from a person with a reason to write. That usually means a few words, in sentence case, about the reader and not about you.'],
        list: [
          '“Question about your Berlin office” tells the reader what is inside.',
          '“Your SDR job post” points to something they recognise.',
          '“Unlock 3x more pipeline today!” tells them it is an advert.',
        ],
      },
      {
        title: 'Why there is no score',
        text: ['A single number for a subject line suggests that a tool can predict opens. It cannot: that depends on your list, your name and your timing. Use this page to remove problems, then test two versions on real people. Judge them by replies, because Apple Mail and security scanners open messages on their own and make open rates unreliable.'],
      },
      {
        title: 'The first line counts too',
        text: ['Inboxes show the start of your email right after the subject, so “I hope this finds you well” wastes the space. Type your real first line above and read the two together.'],
      },
    ],
    faq: [
      ['How long should a subject line be?', 'Under about 40 characters shows in full on most phones. Longer is fine if the important words come first.'],
      ['Should I use the recipient’s name?', 'Sparingly. A first name in the subject is an old mail-merge habit and readers know it. A detail about their company does more.'],
      ['Can I start a cold email with “Re:”?', 'No. It pretends to be a reply, and US law bans deceptive subject lines. It also costs you the reader’s trust as soon as they open it.'],
      ['Do emoji hurt deliverability?', 'There is no simple rule that sends them to spam. In a first email between strangers they mostly make it look like a newsletter.'],
    ],
    related: ['spam-checker', 'domain-checker', 'mailbox-calculator', 'email-header-analyzer'],
    cta: {
      title: 'Test two subjects on real people.',
      description: 'Split a campaign step between versions in Warmbly and compare the replies each one gets.',
      label: 'See campaigns',
      href: '/campaigns/',
    },
  },
  {
    slug: 'email-header-analyzer',
    name: 'Email header analyzer',
    icon: 'search',
    group: 'write',
    blurb: 'Read SPF, DKIM and DMARC results and delivery times.',
    title: 'Email Header Analyzer: SPF, DKIM, DMARC, Delays',
    description: 'Paste email headers to see SPF, DKIM and DMARC results, alignment, spam level and delays between servers. Free, and nothing is uploaded.',
    heading: 'Email header analyzer',
    intro: 'Paste the headers of a message to see whether it passed SPF, DKIM and DMARC, which servers handled it and where it waited.',
    photo: 'lake-motion',
    privacy: 'Headers stay in your browser',
    sections: [
      {
        title: 'What to look at first',
        text: ['Send a message from the mailbox you want to test to one you own at another provider, and open its headers there. Then read three things:'],
        list: [
          '<strong>DMARC.</strong> If it passes, your setup works, whatever the other lines say.',
          '<strong>Which domain signed.</strong> DKIM can pass for your sending service’s domain and not yours. Then it does not count for DMARC.',
          '<strong>The slowest step.</strong> A wait of several minutes at the receiving side often means the message was held back on purpose, which is common for new senders.',
        ],
      },
      {
        title: 'Which lines you can trust',
        text: ['Anyone can write anything into the headers of the mail they send, including a fake “dkim=pass”. The receiving server adds its own results at the top, so this tool reads the first set and ignores the rest. The oldest server lines, at the start of the journey, are the easiest to forge.'],
      },
      {
        title: 'What headers do not show',
        text: ['Gmail does not say in the headers why it chose spam or the inbox. Microsoft adds a spam confidence level, which we show when it is there. For the rest you have to test where mail lands: <a href="/blog/delivery-rate-is-not-inbox-placement/">delivery rate is not inbox placement</a> explains the difference.'],
      },
    ],
    faq: [
      ['Are the headers I paste uploaded?', 'No. They are read in your browser, never sent to us and not included in our analytics. Headers can contain addresses and server names, so it is a fair question to ask of any such tool.'],
      ['Why are there no authentication results?', 'You probably copied them from your Sent folder. The receiving server adds the results, so open the message where it arrived.'],
      ['SPF passes for another domain. Is that a problem?', 'Not if DKIM passes for yours. Many services use their own bounce domain, and DMARC needs only one of the two to match.'],
      ['Why does a step show a delay of zero?', 'Each server stamps its own clock, and clocks differ by a few seconds. When that would give a negative time we show zero.'],
    ],
    related: ['dkim-checker', 'spf-checker', 'dmarc-checker', 'spam-checker'],
    cta: placement,
  },
  {
    slug: 'mailbox-calculator',
    name: 'Mailbox calculator',
    icon: 'chart',
    group: 'plan',
    blurb: 'How many mailboxes and domains your volume needs.',
    title: 'Cold Email Calculator: Mailboxes and Domains',
    description: 'Work out how many mailboxes and domains you need for your cold email volume, with spare capacity and warmup time. Free calculator.',
    heading: 'How many mailboxes do you need?',
    intro: 'Say how many people you want to reach. Get the number of mailboxes and domains, and the date they would be ready.',
    photo: 'reeded-glass',
    privacy: browser,
    sections: [
      {
        title: 'How it is worked out',
        text: [
          'Contacts times emails per contact gives the emails in a month. Divided by 21 working days, that is your daily volume. Divide by what one mailbox can safely send and add 25%, because on any given day some mailboxes are still warming and some are resting.',
          'Domains follow from the number of mailboxes on each. We suggest three. If one domain gets a bad name, every mailbox on it goes down with it, so fewer per domain means a smaller loss.',
        ],
      },
      {
        title: 'Which daily number to use',
        text: ['There is no official figure for cold email. The number depends on the age and health of the mailbox:'],
        list: [
          '<strong>10 to 20 a day</strong> for a mailbox in its first weeks of outreach.',
          '<strong>30 to 50 a day</strong> for a warmed mailbox with few bounces and complaints. Warmbly’s default is 50.',
          '<strong>More than 50</strong> only with weeks of clean numbers behind it. Adding a mailbox is safer than pushing one harder.',
        ],
      },
      {
        title: 'Why warmup time belongs in the plan',
        text: ['A new mailbox needs about three to six weeks of <a href="/warmup/">warmup</a> before it carries its share. If your campaign starts in March, the domains have to be bought in January or early February. Our post on <a href="/blog/how-many-mailboxes-and-domains-cold-email/">mailboxes and domains</a> works through 200, 500 and 1,000 emails a day.'],
      },
    ],
    faq: [
      ['How many mailboxes do I need for 1,000 cold emails a day?', 'About 25 at 50 emails each: 20 to carry the volume and 5 spare. With three on each domain, that is nine domains.'],
      ['Should I use my main domain for cold email?', 'Better not. Buy separate domains that resemble it and forward them to your website. If one is damaged, your invoices and customer emails are not affected.'],
      ['Do warmup emails count towards the daily number?', 'The calculator counts cold emails only. Warmbly keeps warmup in a budget of its own, up to 40 a day by default.'],
      ['Do these numbers guarantee inbox placement?', 'No. They keep each mailbox and domain from carrying too much. Placement also depends on your list, your message and your reputation.'],
    ],
    related: ['domain-checker', 'spf-generator', 'dmarc-generator', 'spam-checker'],
    cta: domains,
  },
  {
    slug: 'email-permutator',
    name: 'Email permutator',
    icon: 'contact',
    group: 'plan',
    blurb: 'List the likely addresses for a name at a company.',
    title: 'Email Permutator: Guess a Work Email Address',
    description: 'Enter a name and company domain to list the likely work email addresses. Free, with advice on verifying them before you send.',
    heading: 'Email permutator',
    intro: 'Enter a name and a company domain to list the address formats companies use most.',
    photo: 'paint-blue',
    privacy: browser,
    sections: [
      {
        title: 'Verify before you send',
        text: [
          'At most one or two of these addresses exist. Sending to all of them and waiting to see what bounces is the quickest way to ruin a mailbox: a bounce rate of 5% is enough for Amazon SES to review an account, and this would give you more than 90%.',
          'Run the list through an email verifier and write only to the address it confirms. Some domains accept every address, so a verifier can only answer “unknown” for them. Leave those out, or ask for the address another way.',
        ],
      },
      {
        title: 'Find the format instead of guessing',
        text: ['A company nearly always uses one format for everybody. Look for any published address at the domain, on a press page, in a job post or in a PDF, and apply its pattern. That gives you one good guess and not eighteen.'],
      },
      {
        title: 'Finding an address does not give you permission',
        text: ['The rules on writing to someone at work differ by country, and in parts of Europe you need consent first. Write only where you have a relevant reason, say who you are and make it easy to opt out. Our <a href="https://docs.warmbly.com/learn/cold-email-rules/">cold email rules</a> page covers the main laws.'],
      },
    ],
    faq: [
      ['What is the most common work email format?', 'First name, a dot and last name is common at larger companies, and the first name alone at small ones. That is why both are at the top of the list.'],
      ['Does this tool check whether the addresses exist?', 'No. It only builds the list. A check would mean contacting the company’s mail server, which this page does not do.'],
      ['How are accents and special letters handled?', 'They are changed to plain letters, since that is how most companies write addresses: Zoë becomes zoe, and O’Brien becomes obrien.'],
      ['Is the name I enter stored?', 'No. The list is made in your browser and nothing is sent anywhere.'],
    ],
    related: ['mx-lookup', 'subject-line-tester', 'spam-checker', 'mailbox-calculator'],
    cta: {
      title: 'Send to the ones that are real.',
      description: 'Import your verified contacts, write a short sequence and let Warmbly spread it across your mailboxes.',
      label: 'See campaigns',
      href: '/campaigns/',
    },
  },
];

export const toolBySlug = (slug: string): Tool => {
  const tool = tools.find((t) => t.slug === slug);
  if (!tool) throw new Error(`No free tool named "${slug}"`);
  return tool;
};
export const toolHref = (tool: Tool) => `/tools/${tool.slug}/`;
