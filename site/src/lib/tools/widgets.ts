import { buildDmarc, buildSpf, permutations, type Built } from './build';
import { PHONE_SUBJECT, checkSubject, scoreEmail } from './content';
import { newLookup, parseDomain } from './dns';
import { checkDomain, type DomainCheck } from './domain';
import { analyzeHeaders } from './headers';
import { plan, planning, weeksFrom } from './planner';
import { clearReport, showList, showMessage, showReport } from './render';

const find = <T extends HTMLElement = HTMLElement>(root: ParentNode, selector: string) => root.querySelector<T>(selector)!;
const field = <T extends HTMLElement = HTMLInputElement>(root: ParentNode, name: string) => find<T>(root, `[name="${name}"]`);

let counted = false;
/** Counts that a tool was used. What was typed is never part of it. */
function used(card: HTMLElement) {
  if (counted) return;
  counted = true;
  (window as { posthog?: { capture(event: string, properties: object): void } }).posthog?.capture('free_tool_used', { tool: card.dataset.tool });
}

function fieldError(input: HTMLElement, message: string) {
  const note = find(input.closest('form')!, `#${input.getAttribute('aria-describedby')}`);
  input.setAttribute('aria-invalid', String(!!message));
  note.textContent = message;
  note.hidden = !message;
}

function debounce(run: () => void, ms = 250) {
  let timer = 0;
  return () => {
    clearTimeout(timer);
    timer = window.setTimeout(run, ms);
  };
}

function copyButtons(card: HTMLElement) {
  card.querySelectorAll<HTMLButtonElement>('[data-copy]').forEach((button) => {
    const label = button.textContent!.trim();
    button.addEventListener('click', async () => {
      const source = find(card, button.dataset.copy!);
      const text = source.matches('ul') ? [...source.children].map((c) => c.textContent).join('\n') : source.textContent!;
      try {
        await navigator.clipboard.writeText(text);
        button.textContent = 'Copied';
      } catch {
        // No clipboard access: select the text so the keyboard shortcut works.
        getSelection()?.selectAllChildren(source);
        button.textContent = 'Press Ctrl or ⌘ C';
      }
      setTimeout(() => (button.textContent = label), 1800);
    });
  });
}

function domainTool(card: HTMLElement, form: HTMLFormElement) {
  const result = find(card, '[data-result]');
  const input = field(form, 'domain');
  const selector = form.querySelector<HTMLInputElement>('[name="selector"]');
  let run = 0;
  form.addEventListener('submit', async (event) => {
    event.preventDefault();
    const domain = parseDomain(input.value);
    fieldError(input, domain ? '' : 'Enter a domain such as yourcompany.com, or an address on it.');
    if (!domain) return input.focus();
    const named = selector?.value.trim().toLowerCase().replace(/\._domainkey.*$/, '') || undefined;
    if (selector) {
      const valid = !named || /^[a-z0-9_-]+(\.[a-z0-9_-]+)*$/.test(named);
      fieldError(selector, valid ? '' : 'A selector has only letters, numbers, dots, dashes and underscores.');
      if (!valid) return selector.focus();
    }
    const current = ++run;
    result.setAttribute('aria-busy', 'true');
    showMessage(result, `Looking up ${domain}…`);
    try {
      const report = await checkDomain(card.dataset.check as DomainCheck, domain, newLookup(), named);
      if (current !== run) return;
      showReport(result, report);
      used(card);
    } catch {
      if (current === run) showMessage(result, 'The check stopped unexpectedly. Try again.');
    } finally {
      if (current === run) result.removeAttribute('aria-busy');
    }
  });
}

function spamChecker(card: HTMLElement, form: HTMLFormElement) {
  const result = find(card, '[data-result]');
  const subject = field(form, 'subject');
  const body = field<HTMLTextAreaElement>(form, 'body');
  const update = () => {
    if (!subject.value.trim() && !body.value.trim()) return clearReport(result);
    showReport(result, scoreEmail(subject.value, body.value));
    used(card);
  };
  form.addEventListener('input', debounce(update));
  form.addEventListener('submit', (event) => event.preventDefault());
  find(form, '[data-example]').addEventListener('click', () => {
    subject.value = 'Limited time offer for {{company}}';
    body.value = 'Hi {{first_name}},\n\nWe guarantee more meetings, risk free!!\n\nClick here to claim your discount: https://example.com/offer\n\nJo';
    update();
  });
  update();
}

function subjectTester(card: HTMLElement, form: HTMLFormElement) {
  const result = find(card, '[data-result]');
  const subject = field(form, 'subject');
  const preview = field(form, 'preview');
  const cut = (text: string) => ([...text].length > PHONE_SUBJECT ? `${[...text].slice(0, PHONE_SUBJECT).join('').trimEnd()}…` : text);
  const update = () => {
    const text = subject.value.trim();
    find(card, '[data-desktop-subject]').textContent = text || 'Your subject line';
    find(card, '[data-phone-subject]').textContent = cut(text) || 'Your subject line';
    card.querySelectorAll('[data-preview-text]').forEach((node) => (node.textContent = preview.value.trim() || 'The first line of your email shows here'));
    if (!text) return clearReport(result);
    showReport(result, checkSubject(text));
    used(card);
  };
  form.addEventListener('input', debounce(update, 150));
  form.addEventListener('submit', (event) => event.preventDefault());
  update();
}

function headerAnalyzer(card: HTMLElement, form: HTMLFormElement) {
  const result = find(card, '[data-result]');
  const input = field<HTMLTextAreaElement>(form, 'headers');
  form.addEventListener('submit', (event) => {
    event.preventDefault();
    const report = analyzeHeaders(input.value);
    fieldError(input, report ? '' : 'No email headers found. Paste the original message, starting from the first line.');
    if (!report) {
      clearReport(result);
      return input.focus();
    }
    showReport(result, report);
    used(card);
    result.scrollIntoView({ block: 'nearest', behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth' });
  });
}

function generator(card: HTMLElement, form: HTMLFormElement, build: () => Built) {
  const update = () => {
    const { host, value, notes, errors } = build();
    find(card, '[data-host]').textContent = host;
    find(card, '[data-value]').textContent = value;
    showList(find(card, '[data-notes]'), notes);
    showList(find(card, '[data-errors]'), errors);
  };
  form.addEventListener('input', () => {
    update();
    used(card);
  });
  form.addEventListener('submit', (event) => event.preventDefault());
  update();
}

const spfGenerator = (card: HTMLElement, form: HTMLFormElement) => generator(card, form, () => {
  const data = new FormData(form);
  return buildSpf({
    includes: data.getAll('include').map(String),
    extra: String(data.get('extra')),
    ips: String(data.get('ips')),
    mx: data.has('mx'),
    ending: data.get('ending') === '-all' ? '-all' : '~all',
  });
});

const dmarcGenerator = (card: HTMLElement, form: HTMLFormElement) => generator(card, form, () => {
  const data = new FormData(form);
  return buildDmarc({
    domain: String(data.get('domain')),
    policy: String(data.get('policy')),
    subdomains: String(data.get('subdomains')),
    rua: String(data.get('rua')),
    strictDkim: data.has('adkim'),
    strictSpf: data.has('aspf'),
  });
});

function permutator(card: HTMLElement, form: HTMLFormElement) {
  const list = find(card, '[data-addresses]');
  const update = () => {
    const addresses = permutations(field(form, 'first').value, field(form, 'last').value, field(form, 'domain').value);
    showList(list, addresses);
    find(card, '[data-count]').textContent = addresses.length ? `${addresses.length} possible addresses` : 'Enter a first name and a domain';
    find<HTMLButtonElement>(card, '[data-copy]').hidden = !addresses.length;
    if (addresses.length) used(card);
  };
  form.addEventListener('input', update);
  form.addEventListener('submit', (event) => event.preventDefault());
  update();
}

function planner(card: HTMLElement, form: HTMLFormElement) {
  const names = ['contacts', 'steps', 'cap', 'perDomain'] as const;
  const date = new Intl.DateTimeFormat('en-GB', { day: 'numeric', month: 'long' });
  find(card, '[data-ready]').textContent = `${date.format(weeksFrom(new Date(), planning.weeksMin))} to ${date.format(weeksFrom(new Date(), planning.weeksMax))}`;
  const update = () => {
    const input = Object.fromEntries(names.map((n) => [n, field(form, n).valueAsNumber])) as Record<(typeof names)[number], number>;
    for (const n of names) find(form, `output[for="${n}"]`).textContent = input[n].toLocaleString('en-US');
    for (const [key, value] of Object.entries(plan(input))) {
      card.querySelectorAll(`[data-out="${key}"]`).forEach((node) => (node.textContent = value));
    }
  };
  form.addEventListener('input', () => {
    update();
    used(card);
  });
  form.addEventListener('submit', (event) => event.preventDefault());
  update();
}

const widgets: Record<string, (card: HTMLElement, form: HTMLFormElement) => void> = {
  domain: domainTool,
  spam: spamChecker,
  subject: subjectTester,
  headers: headerAnalyzer,
  spfGenerator,
  dmarcGenerator,
  permutator,
  planner,
};

/** Starts the tool on this page. Its form stays disabled until this has run. */
export function startTool(card: HTMLElement) {
  const form = find<HTMLFormElement>(card, 'form');
  // FormData skips a disabled fieldset, so it opens before the first update.
  find<HTMLFieldSetElement>(form, 'fieldset').disabled = false;
  widgets[card.dataset.widget!](card, form);
  copyButtons(card);
}
