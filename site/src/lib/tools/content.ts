// Mirrors Score in internal/pkg/warmlint, so a draft scores the same here and in the campaign editor.
import { plural, worst, type Report, type Row } from './report';

export const triggerWords = [
  'free', 'guarantee', 'guaranteed', 'winner', 'congratulations', 'cash', 'prize', 'cheap', 'discount', 'viagra',
  'casino', 'loan', 'credit', 'bitcoin', 'crypto', 'urgent', 'bonus', 'promo', 'refinance', 'mortgage', 'investment',
  'deal', '100%', 'sale', 'income', 'earnings', 'clearance',
];
export const triggerPhrases = [
  'act now', 'click here', 'risk free', 'risk-free', 'limited time', 'buy now', 'earn money', 'make money',
  'dear friend', 'order now', '100% free', 'double your', 'extra income', 'work from home', 'this is not spam',
  'cash bonus', 'no cost', 'for free', 'money back', 'satisfaction guaranteed',
];

const words = new Set(triggerWords);
const url = /https?:\/\/[^\s"'<>)\]]*/g;
const stacked = /[!?]{2,}/g;

const tokens = (lower: string): string[] => lower.match(/[a-z0-9%]+/g) ?? [];

/** The distinct trigger words and phrases in some text, ignoring link addresses. */
export function triggerTerms(text: string): string[] {
  const lower = text.replace(url, ' ').toLowerCase();
  const found = new Set(tokens(lower).filter((w) => words.has(w)));
  for (const phrase of triggerPhrases) if (lower.includes(phrase)) found.add(phrase);
  return [...found];
}

export function isAllCaps(text: string): boolean {
  return !/\p{Ll}/u.test(text) && (text.match(/\p{L}/gu)?.length ?? 0) >= 4;
}

export const wordCount = (text: string) => text.trim().split(/\s+/).filter(Boolean).length;

export interface Body {
  text: string;
  links: string[];
  images: number;
}

/** Drops the punctuation that ends a sentence, not an address. */
const trimUrl = (link: string) => link.replace(/[.,;:!?)\]}"']+$/, '');
const linksIn = (text: string) => [...text.matchAll(url)].map((m) => trimUrl(m[0]));

/** Plain text as typed, or the words a reader sees when HTML was pasted. */
export function readBody(raw: string): Body {
  if (!/<(?:html|body|div|p|br|table|a|img|span)\b[^>]*>/i.test(raw)) {
    return { text: raw, links: linksIn(raw), images: 0 };
  }
  // DOMParser builds an inert document: no script runs and no image loads.
  const doc = new DOMParser().parseFromString(raw, 'text/html');
  doc.querySelectorAll('style, script, head').forEach((el) => el.remove());
  doc.querySelectorAll('br, p, div, tr, li, h1, h2, h3').forEach((el) => el.append('\n'));
  const text = (doc.body.textContent ?? '').trim();
  const anchors = [...doc.querySelectorAll('a[href]')].map((a) => a.getAttribute('href')!).filter((h) => /^https?:/i.test(h));
  // Every anchor counts; an address shown as text does not count again next to its own anchor.
  const targets = new Set(anchors.map(trimUrl));
  return { text, links: [...anchors, ...linksIn(text).filter((l) => !targets.has(l))], images: doc.images.length };
}

/** The lines a pattern sits on, so the writer can find it. */
function linesWith(subject: string, body: string, terms: string[]): string[] {
  const out: string[] = [];
  const add = (label: string, line: string) => {
    const lower = line.replace(url, ' ').toLowerCase();
    if (terms.some((t) => (words.has(t) ? tokens(lower).includes(t) : lower.includes(t)))) {
      out.push(`${label}: ${line.trim().slice(0, 160)}`);
    }
  };
  add('Subject', subject);
  body.split('\n').forEach((line, i) => add(`Line ${i + 1}`, line));
  return out.slice(0, 8);
}

export function scoreEmail(subject: string, raw: string): Report {
  const subj = subject.trim();
  const { text, links: inBody, images } = readBody(raw);
  const targets = new Set(inBody.map(trimUrl));
  const links = [...linksIn(subj).filter((l) => !targets.has(l)), ...inBody];
  const body = text.trim();
  const rows: Row[] = [];
  let score = 100;
  const deduct = (points: number, row: Row) => {
    score -= points;
    rows.push({ ...row, title: `${row.title} (−${points})` });
  };

  if (!subj) {
    deduct(20, { status: 'fail', title: 'The subject is empty', fix: 'Write a short, specific subject about the reader.' });
  } else if (isAllCaps(subj)) {
    deduct(15, { status: 'fail', title: 'The subject is all capitals', code: [subj], fix: 'Write it in ordinary sentence case.' });
  }

  const punctuation = `${subj}\n${body}`.match(stacked);
  if (punctuation) {
    deduct(10, {
      status: 'warn',
      title: 'Stacked punctuation',
      detail: `Found ${[...new Set(punctuation)].slice(0, 5).join(' and ')}. It reads as an advert.`,
      fix: 'Use one full stop or one question mark.',
    });
  }

  const terms = triggerTerms(`${subj}\n${body}`);
  if (terms.length) {
    deduct(Math.min(terms.length * 8, 40), {
      status: terms.length >= 3 ? 'fail' : 'warn',
      title: `${plural(terms.length, 'spam trigger')}: ${terms.join(', ')}`,
      code: linesWith(subj, body, terms),
      fix: 'Say the same thing in plain words, or cut the sentence.',
    });
  }

  if (links.length > 3) {
    deduct(Math.min((links.length - 3) * 5, 20), { status: 'warn', title: `${links.length} links`, detail: 'A first email from a person rarely has more than one.', fix: 'Keep one link at most on a first email.' });
  }

  if (!body) {
    deduct(25, { status: 'fail', title: 'There is no text in the body', detail: 'Filters cannot read an image.', fix: 'Write the message as text.' });
  } else if (body.length > 15000) {
    deduct(10, { status: 'warn', title: 'The body is very long', fix: 'Cut it to a few short paragraphs and one question.' });
  }

  if (images && body.length < 200) {
    deduct(20, { status: 'fail', title: 'Almost all of this email is images', detail: 'Filters treat hidden text as a way to dodge them.', fix: 'Put the message in text.' });
  } else if (images > 3) {
    deduct(Math.min((images - 3) * 5, 15), { status: 'warn', title: `${images} images`, fix: 'Keep only the one the message needs.' });
  }

  score = Math.max(0, score);
  const status = worst(rows);
  const count = wordCount(body);
  if (!rows.length) rows.push({ status: 'ok', title: 'No trigger words, stacked punctuation or formatting problems found' });
  if (count > 150) {
    rows.push({ status: 'info', title: `${count} words`, detail: 'This does not change the score. Shorter first emails are easier to answer from a phone.' });
  }
  return {
    status,
    score,
    headline: status === 'ok' ? 'Nothing in the wording stands out' : status === 'warn' ? 'A few things to reword' : 'Reword this before you send it',
    summary: [plural(count, 'word'), plural(links.length, 'link'), plural(terms.length, 'trigger')].join(' · '),
    rows,
  };
}

/** Roughly what a phone shows of a subject before cutting it off. */
export const PHONE_SUBJECT = 40;

export function checkSubject(subject: string): Report {
  const text = subject.trim();
  const rows: Row[] = [];
  const length = [...text].length;
  const count = wordCount(text);

  if (length > 70) {
    rows.push({ status: 'warn', title: `${length} characters is long`, detail: 'It will be cut off on phones and in many desktop inboxes.', fix: 'Aim for under 50 characters, with the point in the first few words.' });
  } else if (length > PHONE_SUBJECT) {
    rows.push({ status: 'info', title: `${length} characters`, detail: `Phones show roughly the first ${PHONE_SUBJECT}. Check that the start makes sense on its own.` });
  } else {
    rows.push({ status: 'ok', title: `${length} characters`, detail: 'Short enough to show in full on most phones.' });
  }

  if (/^(re|fwd?)\s*:/i.test(text)) {
    rows.push({ status: 'fail', title: 'Looks like a reply that never happened', detail: 'A made-up Re: or Fwd: misleads the reader. US law (CAN-SPAM) bans deceptive subject lines.', fix: 'Drop the prefix unless this really continues a thread.' });
  }
  if (isAllCaps(text)) rows.push({ status: 'fail', title: 'All capitals', detail: 'It reads as shouting and is a common mark of spam.', fix: 'Use sentence case.' });
  if (/[!?]{2,}/.test(text)) rows.push({ status: 'warn', title: 'Stacked punctuation', fix: 'One mark is enough.' });
  else if (text.includes('!')) rows.push({ status: 'info', title: 'Has an exclamation mark', detail: 'Fine between friends. In a first email it often reads as marketing.' });

  const terms = triggerTerms(text);
  if (terms.length) rows.push({ status: terms.length > 1 ? 'fail' : 'warn', title: `Spam trigger${terms.length > 1 ? 's' : ''}: ${terms.join(', ')}`, fix: 'Say what the email is about instead of what it offers.' });

  const emoji = text.match(/\p{Extended_Pictographic}/gu)?.length ?? 0;
  if (emoji) rows.push({ status: 'info', title: plural(emoji, 'emoji', 'emoji'), detail: 'Emoji mark an email as a newsletter to many readers.' });

  const fields = text.match(/\{\{.*?\}\}|\{[a-z_ ]+\}|\[[a-z_ ]+\]|%[a-z_]+%/gi);
  if (fields) rows.push({ status: 'info', title: `Merge field: ${fields.join(', ')}`, detail: 'The real length depends on what fills it. Set a fallback for contacts where it is empty.' });

  if (count === 1 && !fields) rows.push({ status: 'info', title: 'One word', detail: 'It can work, but it tells the reader little about why you wrote.' });

  const status = worst(rows.filter((r) => r.status !== 'info'));
  const issues = rows.filter((r) => r.status === 'fail' || r.status === 'warn').length;
  return {
    status,
    headline: issues ? plural(issues, 'thing', 'things') + ' to change' : 'Reads like a normal email',
    summary: `${plural(length, 'character')} · ${plural(count, 'word')}`,
    rows,
  };
}
