import { getCollection, type CollectionEntry } from 'astro:content';
import getReadingTime from 'reading-time';

export type BlogPost = CollectionEntry<'blog'>;

/**
 * All publishable posts, newest first. Draft filtering is conventional in
 * Astro 5 (there is no built-in draft support), so every surface that lists
 * posts (index, post routes, RSS, prev/next) must go through this helper
 * rather than calling getCollection('blog') directly.
 *
 * Drafts stay visible in `astro dev` so they can be previewed locally.
 */
export async function getPublishedPosts(): Promise<BlogPost[]> {
  const posts = await getCollection('blog', ({ data }) =>
    import.meta.env.PROD ? data.draft !== true : true,
  );
  return posts.sort((a, b) => b.data.pubDate.valueOf() - a.data.pubDate.valueOf());
}

/** "4 min read", computed from the raw markdown body at build time. */
export function readingTimeOf(post: BlogPost): string {
  return getReadingTime(post.body ?? '').text;
}

/** Word count from the raw markdown body, for BlogPosting.wordCount schema. */
export function wordCountOf(post: BlogPost): number {
  return getReadingTime(post.body ?? '').words;
}

/** Editorial date for article headers: "June 10, 2026". */
export function formatDate(date: Date): string {
  return date.toLocaleDateString('en-US', {
    year: 'numeric',
    month: 'long',
    day: 'numeric',
    timeZone: 'UTC',
  });
}

/** Compact mono-label date for list rows, matching the changelog: "2026-06-10". */
export function isoDate(date: Date): string {
  return date.toISOString().slice(0, 10);
}

/** Distinct tags across published posts with usage counts, most-used first. */
export function tagCounts(posts: BlogPost[]): { tag: string; count: number }[] {
  const counts = new Map<string, number>();
  for (const post of posts) {
    for (const tag of post.data.tags) counts.set(tag, (counts.get(tag) ?? 0) + 1);
  }
  return [...counts.entries()]
    .map(([tag, count]) => ({ tag, count }))
    .sort((a, b) => b.count - a.count || a.tag.localeCompare(b.tag));
}

export interface TagMeta {
  /** The heading on the topic page. */
  label: string;
  /** Search title, 60 characters at most. */
  title: string;
  description: string;
  /** Two or three sentences under the heading, so a topic page says what it holds. */
  intro: string;
}

const TAG_META: Record<string, TagMeta> = {
  warmup: {
    label: 'Email warmup',
    title: 'Email Warmup Articles and Guides | Warmbly',
    description:
      'How email warmup works in practice: ramp curves, shared pools, partner selection, quarantine rules and getting a burned mailbox back into rotation.',
    intro:
      'Email warmup builds a new mailbox’s sender reputation by trading a small, growing amount of real mail with other inboxes. These posts cover how the ramp works, how shared warmup pools are kept clean, and how a mailbox that lost its standing earns it back.',
  },
  deliverability: {
    label: 'Cold email deliverability',
    title: 'Cold Email Deliverability Articles | Warmbly',
    description:
      'Cold email deliverability explained: inbox placement, SPF, DKIM and DMARC alignment, complaint and bounce thresholds, and the bulk sender rules.',
    intro:
      'Deliverability is whether a cold email reaches the inbox rather than the spam folder. These posts cover the difference between delivery and inbox placement, authentication and alignment, the complaint and bounce rates providers act on, and what Google and Microsoft ask of bulk senders.',
  },
  sending: {
    label: 'Cold email sending limits',
    title: 'Cold Email Sending Limits and Volume | Warmbly',
    description:
      'How much cold email one mailbox can send, how many mailboxes and domains a daily target needs, and why limits belong to the mailbox, not the server.',
    intro:
      'Safe cold email volume is planned per mailbox, not per account. These posts work through how many emails one mailbox can send in a day, how many mailboxes and domains a daily target needs, and why raising a single limit is rarely the answer.',
  },
  policy: {
    label: 'Warmup pool policy',
    title: 'Warmup Pool Policy and Thresholds | Warmbly',
    description:
      'The rules Warmbly enforces in its shared warmup pools: the complaint, bounce and spam placement lines, when a mailbox is quarantined and why.',
    intro:
      'A shared warmup pool is only as good as its worst member, so the rules have to be written down. These posts set out the complaint, bounce and spam placement thresholds Warmbly acts on, and the reasoning behind acting earlier than mailbox providers do.',
  },
  'open-source': {
    label: 'Open source cold email',
    title: 'Open Source Cold Email Articles | Warmbly',
    description:
      'Running cold email on open source: what self-hosting Warmbly gives you, what it costs to operate and when the hosted cloud is the better call.',
    intro:
      'Warmbly is open source under Apache 2.0, and the hosted service and a self-hosted instance run the same code. These posts cover what self-hosting gives you, what it asks of you, and when the hosted cloud is the better choice.',
  },
};

/** Title, description and intro for a topic page; a tag without an entry gets a plain fallback. */
export function tagMeta(tag: string): TagMeta {
  return (
    TAG_META[tag] ?? {
      label: tag,
      title: `${tag}: cold email articles | Warmbly`.slice(0, 60),
      description: `Articles about ${tag} from the team building Warmbly, the open-source cold email and warmup platform.`,
      intro: `Articles about ${tag} from the team building Warmbly.`,
    }
  );
}
