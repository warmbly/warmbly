// The site-wide FAQ, shared by /faq/ and the agent-facing text files.
// Product answers follow CLAUDE.md and the docs; residency, SOC 2 and
// billing answers are the company's own statements.
export const faqGroups = [
  {
    id: 'warmup', title: 'Warmup',
    items: [
      ['How long does warmup take?', 'Most new mailboxes need three to six weeks. Warmup starts at 10 emails a day and adds one a day up to 40, and inbox placement usually settles over the same stretch.'],
      ['Should warmup keep running once I start sending campaigns?', 'Yes. Warmup runs alongside cold sending, so a dip in reputation shows up and gets corrected before your campaigns feel it.'],
      ['What takes a mailbox out of the warmup pool?', 'A complaint rate of 0.10% or more, a bounce rate of 5% or more, or deleting and junking warmup mail it received. Landing in spam alone only slows warmup down until placement recovers.'],
      ['Do the free and Regular pools mix?', 'Only on proven terms. The free pool holds the mailboxes of workspaces in their free trial and of workspaces that kept the free plan after it closed to new workspaces. A paying mailbox can borrow those that have been healthy members for at least three days, and a free mailbox only writes back to a paying inbox that wrote to it first.'],
      ['Is self-hosting free?', 'Yes. Warmbly is Apache 2.0 and free to run, with unlimited mailboxes. Its warmup only pairs the mailboxes on your instance, with no shared pool, so it does far less for deliverability; self-hosted instances do not link to the Warmbly Cloud pool. If deliverability is what you need, use Warmbly Cloud. Self-hosting suits teams that want to own the whole stack. Warmbly does not support self-hosted instances; the community helps on Discord.'],
    ],
  },
  {
    id: 'sending', title: 'Sending',
    items: [
      ['How many cold emails can one mailbox send?', '50 a day by default, with a pause of 90 to 420 seconds before each send, drawn fresh every time. You can change it per mailbox up to 5,000, and the dashboard warns you past 100. Start a new mailbox at 10 to 20 a day and grow from there.'],
      ['Do you rotate IP addresses?', 'No, on purpose. Your mailbox provider delivers your email from its own servers, so recipients never see Warmbly’s address. What providers do notice is where your mailbox signs in from, so Warmbly keeps that stable.'],
      ['Can my sending be kept apart from other customers?', 'On Business and Enterprise, your mailboxes sign in to their providers from an address no other customer uses.'],
      ['Which mailboxes can I connect?', 'Google Workspace and Gmail, Microsoft 365 and Outlook, and any mailbox with IMAP and SMTP, which covers iCloud, Zoho and most hosts.'],
    ],
  },
  {
    id: 'inbox', title: 'Inbox and replies',
    items: [
      ['How does Warmbly know someone replied?', 'Replies are matched to the email they answer by its thread headers, even when the person writes back from another address. Out-of-office notices and autoresponders are recognised from their headers and never count as replies.'],
      ['Can I see every mailbox in one place?', 'Yes. Every connected mailbox feeds one inbox, and you can narrow it to a mailbox, a tag or a label at any time.'],
      ['Are open rates reliable?', 'More than most. Warmbly counts people only: privacy proxies, link scanners and instant machine opens are kept as proof of delivery but never counted. Replies are still the better signal.'],
    ],
  },
  {
    id: 'security', title: 'Security and data',
    items: [
      ['Where is my data stored?', 'In AWS, in us-east-1. A self-hosted instance stores everything on your own servers.'],
      ['How are mailbox credentials stored?', 'Encrypted at rest with a dedicated credentials key, kept separate from the data key your workspace uses for message content and integration tokens. Plain keys are only ever held briefly in memory.'],
      ['Do you have SOC 2?', 'A SOC 2 Type II audit is in progress. We can share a bridge letter once the report is issued.'],
    ],
  },
  {
    id: 'billing', title: 'Billing',
    items: [
      ['Is there a free trial?', 'Yes. The first workspace an owner creates gets 14 days free with no card: two mailboxes warming, 20 cold emails a day and the unified inbox. After it, mailboxes and warmup need a paid plan, from $29 a month with unlimited mailboxes and warmup. Workspaces that already had the free plan keep it.'],
      ['Do you charge per email?', 'No. Each plan includes a daily send budget. Unused volume doesn’t carry over.'],
      ['What is your refund policy?', 'A full refund within 14 days of a paid purchase if Warmbly didn’t work for you.'],
    ],
  },
] as const;
