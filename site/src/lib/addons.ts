// Prices for domains, mailboxes and social accounts. Stated once so the feature pages, the
// pricing page and the agent-facing text files cannot disagree. Every line
// follows docs/content/docs/guides/buy-mailboxes.mdx and social.mdx.

/** First-year USD per purchased mailbox per month by plan, Google or Microsoft alike (internal/app/instancesettings/store_retail.go). */
export const mailboxPrice = { standard: 3, agency: 2.8, agencyPro: 2.5 };
/** The price on every plan but the agency ones; the illustrations use it. */
export const MAILBOX_PRICE = mailboxPrice.standard;
export const MAILBOX_INCREASE = 2;
/** "$3" for whole dollars, "$2.50" otherwise. */
export const money = (n: number) => `$${Number.isInteger(n) ? n : n.toFixed(2)}`;
/** "$2.50 to $3". */
export const mailboxPriceRange = `${money(mailboxPrice.agencyPro)} to ${money(mailboxPrice.standard)}`;
/** The three prices in one clause. */
export const mailboxPriceLadder = `${money(mailboxPrice.standard)}/month each in year one (${money(mailboxPrice.agency)} on Agency and ${money(mailboxPrice.agencyPro)} on Agency Pro), then +${money(MAILBOX_INCREASE)}/month per mailbox`;
export const mailboxRate = (base: number) => `${money(base)}/month each in year one, then ${money(base + MAILBOX_INCREASE)}/month`;
/** A plan-card or comparison line about mailboxes sold in the app, which carries the two provider logos. */
export const sellsMailboxes = (line: string) => /bought in the app|month each in year one/.test(line);
/** The most mailboxes one purchased domain holds. */
export const MAILBOXES_PER_DOMAIN = 5;
/** Extensions the domain search offers. */
export const DOMAIN_EXTENSIONS = ['.com', '.co', '.io', '.net', '.org', '.ai'];

/** USD per connected social account per month, by plan. */
export const socialPrice = { standard: 49, agency: 32, agencyPro: 19, enterprise: 19 };

export const socialChannels = [
  { id: 'linkedin', name: 'LinkedIn' },
  { id: 'instagram', name: 'Instagram' },
  { id: 'whatsapp', name: 'WhatsApp' },
  { id: 'telegram', name: 'Telegram' },
  { id: 'facebook', name: 'Facebook' },
] as const;
export type SocialChannelId = (typeof socialChannels)[number]['id'];

const channelNames = socialChannels.map((c) => c.name);
/** LinkedIn accounts each plan includes per workspace (plans.social_accounts_included). */
export const linkedInIncluded = { grow: 1, business: 5 };
export const linkedInAccounts = (n: number) => `${n} LinkedIn ${n === 1 ? 'account' : 'accounts'}`;
export const includedLinkedIn = `Grow includes ${linkedInAccounts(linkedInIncluded.grow)} and Business includes ${linkedInIncluded.business}. An ${channelNames.slice(1, -1).join(', ')} or ${channelNames.at(-1)} account can take the place of a LinkedIn one.`;
/** The same in the shortest form, for descriptions and comparison cells. */
export const includedLinkedInShort = `Grow includes ${linkedInAccounts(linkedInIncluded.grow)} and Business ${linkedInIncluded.business}.`;
export const socialPricing = `${includedLinkedIn} Each account beyond that costs ${money(socialPrice.standard)} a month. Starter pays ${money(socialPrice.standard)} per account a month, Agency ${money(socialPrice.agency)}, Agency Pro ${money(socialPrice.agencyPro)} and Enterprise ${money(socialPrice.enterprise)}.`;

/** A plan-card line about social accounts, at the plan's price. */
export const socialLine = (n: number) => `LinkedIn and social steps, ${money(n)} an account a month`;
/** A plan-card or comparison line about social accounts, which carries the five channel logos. */
export const sellsSocial = (line: string) => /LinkedIn (and social|accounts)/.test(line);
/** "LinkedIn, Instagram, WhatsApp, Telegram and Facebook" */
export const channelList = `${channelNames.slice(0, -1).join(', ')} and ${channelNames[channelNames.length - 1]}`;

// ---------------------------------------------------------------------------
// Domains and mailboxes
// ---------------------------------------------------------------------------

export const mailboxesSummary =
  `Buy new sending domains and Google Workspace or Microsoft 365 mailboxes inside Warmbly, or put new mailboxes on a domain you already own. Warmbly registers the domain, publishes its mail records, creates the mailboxes and connects them to your workspace with warmup on. Mailboxes are ${mailboxPriceLadder}. Domains are sold at cost.`;

export const mailboxFacts: [string, string][] = [
  ['Mailbox price', `${mailboxPriceLadder}. Google Workspace and Microsoft 365 cost the same. A client workspace of an agency pays its agency's rate. The first month is paid with the order, then monthly.`],
  ['Domain price', 'At cost: the registry price shown in search, with what it renews at shown before you pay. Premium names are not offered.'],
  ['Extensions', `${DOMAIN_EXTENSIONS.join(', ')}. Search is limited to extensions with a good reputation for mail.`],
  ['Per domain', `Up to ${MAILBOXES_PER_DOMAIN} mailboxes, on one provider. To have both Google and Microsoft mailboxes, buy them on separate domains.`],
  ['Your own domain', 'A domain registered elsewhere can take mailboxes bought here, with nothing charged for the domain. Connect it through Cloudflare, by changing its nameservers, or by adding DNS records yourself.'],
  ['Needs', 'A Warmbly plan. Purchases are paid from the workspace balance, and a saved card covers whatever the balance does not.'],
  ['Leaving', 'A domain is never locked in: its transfer code is available on request. A mailbox cancels at the end of the month it is paid for.'],
];

/** The six steps the order page shows after payment. */
export const setupSteps: [string, string][] = [
  ['Register', 'The domain is registered'],
  ['DNS', 'The domain’s DNS is set up, with forwarding to your website if you asked for it'],
  ['Mail authentication', 'MX, SPF, DKIM and DMARC records are published'],
  ['Mailboxes', 'The mailboxes are created with their names'],
  ['Connect', 'Warmbly is given access to the mailboxes'],
  ['Ready', 'The mailboxes are connected to your workspace'],
];

/** Ways to connect a domain registered somewhere else. */
export const ownDomainMethods: { title: string; you: string; warmbly: string }[] = [
  {
    title: 'Connect Cloudflare',
    you: 'Sign in with Cloudflare, or paste an API token for the zone.',
    warmbly: 'Adds every record the domain needs in your Cloudflare zone and keeps them up to date. Nothing else in the zone changes.',
  },
  {
    title: 'Change nameservers',
    you: 'Replace the domain’s nameservers at your registrar with the two Warmbly shows.',
    warmbly: 'Copies the records the domain serves today, so your website keeps working, then keeps every mail record right.',
  },
  {
    title: 'Add DNS records',
    you: 'Keep your DNS where it is and add the records Warmbly lists.',
    warmbly: 'Watches for the records, marks each one found or not found yet, and emails you the ones still missing.',
  },
];

export const mailboxesFaq: [string, string][] = [
  ['Can I buy cold email mailboxes and domains inside Warmbly?', `Yes. On Mailboxes, open Add and choose Buy new mailboxes. Search for a domain, set the people the mailboxes send as, and pay. Warmbly registers the domain, publishes its MX, SPF, DKIM and DMARC records, creates Google Workspace or Microsoft 365 mailboxes and connects them to your workspace with warmup on. Mailboxes are ${mailboxPriceLadder}. Domains are sold at cost.`],
  ['How long until the new mailboxes are ready?', 'Registering the domain and publishing its records usually takes a few minutes. Creating the mailboxes at Google or Microsoft can take from a few hours to a couple of days. The order page shows each step live, nothing is needed from you meanwhile, and you get a notification when the order is ready.'],
  ['Can I send cold email from a new mailbox straight away?', 'It should warm first. Warmup is turned on for each new mailbox, and a new mailbox should warm for a few weeks before it carries cold campaigns. With the default ramp-up it then starts cold sending at five a day and earns more as real recipients reply, up to the mailbox’s daily cap of 50. No starting volume guarantees inbox placement.'],
  ['How many domains and mailboxes should I buy?', 'Two or three domains per brand rather than one, with about three mailboxes on each. Cold outreach is safer spread across many mailboxes sending a modest amount each, and separate domains mean a problem with one does not stop the others. Keep your main company domain out of cold outreach. Neither the number of domains nor how they are named guarantees inbox placement.'],
  ['Can I use a domain I already own?', 'Yes. The domain stays registered where it is and nothing is charged for it. Connect it by letting Warmbly add the records in your Cloudflare zone, by changing its nameservers, or by adding the DNS records yourself, then buy mailboxes on it as you would on a new domain.'],
  ['Am I locked in to Warmbly for the domain?', 'No. Choose Transfer out on the domain to unlock it and get its transfer authorization code, then start the transfer at the registrar you are moving to. Moving the registration does not move the mailboxes, so copy the mail records first or cancel the mailboxes before you move it.'],
  ['How are purchased mailboxes billed?', `You pay for the first month at checkout. Mailboxes cost ${mailboxPriceLadder}. The increase applies once, at the first renewal on or after each mailbox’s first anniversary. Warmbly bills them together monthly from your workspace balance. Your saved card covers any shortfall. Domains renew yearly, charged 30 days before they expire after a notice 37 days ahead, and auto-renew can be turned off per domain.`],
  ['What happens to purchased mailboxes if my plan ends?', 'They stay yours and keep billing. Reading and replying keep working for the whole workspace, and campaign sending and warmup on them pause until a plan is active again.'],
  ['Can I buy mailboxes through the API or the CLI?', 'Yes. Search, quotes, orders, domains, DNS records and mailboxes are all in the API behind the READ_STORE and MANAGE_STORE permissions, and the warmbly CLI has the same store under warmbly store. Buying by API spends the workspace balance like buying in the dashboard.'],
  ['Does this work on a self-hosted instance?', 'Yes, once the operator adds a GraphKit API key in the admin panel or the environment. The operator sets the mailbox price and any markup on domains, and decides whether workspaces pay.'],
];

// ---------------------------------------------------------------------------
// Social accounts
// ---------------------------------------------------------------------------

export const socialSummary =
  `Add social steps to your email campaigns, search LinkedIn for leads and answer messages in the unified inbox. ${includedLinkedIn}`;

/** The actions a campaign step can run, on the channels that offer each one. */
export const socialActions: [string, string][] = [
  ['Connection request', 'Ask to connect, with an optional note, and branch on whether they accept.'],
  ['Message', 'A direct message. On LinkedIn it reaches 1st-degree connections only.'],
  ['InMail', 'Message someone outside the account’s network, with Premium, Sales Navigator or Recruiter.'],
  ['Voice note', 'One recording for everyone, or a script each contact hears in the account’s own voice.'],
  ['Profile visit', 'View the contact’s profile, a day or two before an invite.'],
  ['Follow', 'Follow the contact without connecting.'],
  ['Like a post', 'React to the contact’s most recent post.'],
  ['Comment on a post', 'Comment on their latest post with one of the comments you wrote.'],
  ['Endorse skills', 'Endorse up to 3 skills of a 1st-degree connection.'],
  ['Withdraw invite', 'Withdraw a connection request this campaign sent that is still waiting.'],
];

/** What a campaign can branch on after a social step. */
export const socialBranches = ['Replied on social', 'Accepted a LinkedIn invite', 'Invite still pending', 'Has an Open Profile'];

/** The consent bases WhatsApp, Telegram and Facebook steps require. */
export const consentBases: [string, string][] = [
  ['Opt-in', 'They asked to be contacted on this channel'],
  ['Existing conversation', 'You already talk to them there'],
  ['Imported with consent', 'They came from a list collected with consent for this channel'],
  ['Friend', 'They are a Facebook friend of the account (Facebook only)'],
];

export const socialFacts: [string, string][] = [
  ['Channels', `${channelList}.`],
  ['Price', `${socialPricing} Every LinkedIn account includes lead search.`],
  ['Campaign steps', `${socialActions.map(([a]) => a.toLowerCase()).join(', ')}, on the channels that offer each one.`],
  ['Lead search', 'LinkedIn only: classic people search, Sales Navigator leads and accounts, and Recruiter, with the filters each one offers.'],
  ['Replies', 'Social messages land in the unified inbox under Social. A reply on any channel counts as the contact’s reply and stops their sequence on every channel when Stop on reply is on.'],
  ['Consent', 'WhatsApp, Telegram and Facebook steps only run for a contact with a consent basis recorded on that channel. LinkedIn and Instagram need none.'],
  ['Needs', 'A Warmbly plan, or your own GraphKit workspace linked in, which Warmbly does not charge for and which works on every plan.'],
];

export const socialFaq: [string, string][] = [
  ['Can I run LinkedIn outreach and cold email in the same campaign?', `Yes. A Warmbly campaign can run social steps next to its emails: connection requests, messages, InMail, voice notes, profile visits, follows, likes, comments and endorsements, on ${channelList}. It can branch on whether a contact replied on social, accepted a LinkedIn invite, still has an invite pending or has an Open Profile.`],
  ['What does LinkedIn and social outreach cost?', `${socialPricing} LinkedIn lead search is included with every LinkedIn account. The AI search builder uses your AI balance.`],
  ['Which channels are supported?', `${channelList}. Each step runs from an account on its own channel, and each contact stays on one account per channel.`],
  ['Does a LinkedIn reply stop the email sequence?', 'Yes. A reply on any channel from a contact in a campaign counts as their reply. It is classified like an email reply, stops their sequence on every channel when Stop on reply is on, runs reply branches, and sends the same notification and campaign.reply_received webhook, with the channel it came on.'],
  ['Can I find leads on LinkedIn from Warmbly?', 'Yes. In the lead finder, choose LinkedIn as the source and search classic people search, Sales Navigator leads and accounts, or Recruiter. Paste a LinkedIn or Sales Navigator search address to start from its filters, or describe who you want and the AI search builder turns it into filters you can review. LinkedIn search gives no email address, so turn on Find work emails to look one up, and only an address that verifies is charged.'],
  ['How do you keep an account inside its limits?', 'Each account has a daily limit for every action its channel offers, a weekly invite limit on LinkedIn, the hours and days it works in its time zone, and a warm-up that ramps a new account’s limits over a few weeks. A limit above what the network tolerates for the account is refused. None of this guarantees that a network will not restrict an account.'],
  ['Do you store my LinkedIn password?', 'No. The password, cookie, phone number or code you enter goes to GraphKit, the partner that runs the connection, once, to sign in. It is never stored by Warmbly or written into a request log. WhatsApp and Telegram connect by scanning a QR code from the phone.'],
  ['Who can I message on WhatsApp, Telegram and Facebook?', 'Only people who agreed to hear from you. Before a step on one of those channels runs, the contact needs a consent basis recorded on that channel: opt-in, an existing conversation, imported with consent, or a Facebook friend. A contact with none is passed over or leaves the campaign, as the step says.'],
  ['What if connecting an account does not finish?', 'If the sign-in fails, you cancel it, or it expires, the first month it charged is refunded to the balance in full. Reconnecting an account a network signed out is never charged and keeps its settings and history.'],
  ['Can I use social accounts I already run in GraphKit?', 'Yes. Link that GraphKit workspace instead: its accounts appear in Warmbly, your GraphKit plan bills them, and Warmbly charges nothing for them. Linking works on every Warmbly plan, free included.'],
  ['Does this work on a self-hosted instance?', 'Yes, when the instance has a GraphKit connection, set in the admin panel or by environment. An instance that charges nothing for the store charges nothing for social accounts either.'],
];

/** The add-on lines the pricing page and its markdown twin list. */
export const addonLines: string[] = [
  `Mailboxes bought in the app: Google Workspace or Microsoft 365, ${mailboxPriceLadder}; domains at cost.`,
  socialPricing,
];
