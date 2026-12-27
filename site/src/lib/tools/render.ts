// Draws reports with textContent only: DNS records and pasted headers are other people's text.
import type { Report, Row, Status } from './report';

const tones: Record<Status, string> = {
  ok: 'bg-emerald-50 text-emerald-700',
  warn: 'bg-amber-50 text-amber-700',
  fail: 'bg-rose-50 text-rose-700',
  info: 'bg-sky-50 text-sky-700',
};
const spoken: Record<Status, string> = { ok: 'Good', warn: 'Improve', fail: 'Fix', info: 'Note' };

function el<K extends keyof HTMLElementTagNameMap>(tag: K, className = '', ...children: (Node | string)[]): HTMLElementTagNameMap[K] {
  const node = document.createElement(tag);
  if (className) node.className = className;
  node.append(...children);
  return node;
}

/** The icon for a status, cloned from the templates ToolCard.astro renders. */
function badge(status: Status, size: string): HTMLElement {
  const icon = document.querySelector<HTMLTemplateElement>(`#status-${status}`)!.content.cloneNode(true);
  return el('span', `grid shrink-0 place-items-center rounded-full ${size} ${tones[status]}`, icon, el('span', 'sr-only', `${spoken[status]}: `));
}

function rowItem(row: Row): HTMLLIElement {
  const body = el('div', 'min-w-0 flex-1');
  body.append(el('p', 'text-[15px] font-medium leading-snug text-slate-900 [overflow-wrap:anywhere]', row.title));
  if (row.detail) body.append(el('p', 'mt-1 text-[14px] leading-[1.6] text-slate-600 [overflow-wrap:anywhere]', row.detail));
  if (row.code?.length) {
    body.append(el('pre', 'mt-2.5 max-h-56 overflow-y-auto whitespace-pre-wrap rounded-[8px] bg-slate-50 px-3 py-2.5 font-mono text-[12.5px] leading-[1.6] text-slate-700 ring-1 ring-slate-200/80 [overflow-wrap:anywhere]', row.code.join('\n')));
  }
  if (row.facts?.length) {
    const facts = el('dl', 'mt-2.5 space-y-1.5 text-[13.5px]');
    for (const [name, value] of row.facts) {
      facts.append(el('div', 'grid grid-cols-[6.5rem_1fr] gap-3', el('dt', 'text-slate-500 [overflow-wrap:anywhere]', name), el('dd', 'text-slate-800 [overflow-wrap:anywhere]', value)));
    }
    body.append(facts);
  }
  if (row.fix) body.append(el('p', 'mt-2 text-[14px] leading-[1.6] text-slate-700 [overflow-wrap:anywhere]', el('span', 'font-medium text-slate-900', 'What to do: '), row.fix));
  if (row.link) {
    const link = el('a', 'mt-2 inline-flex text-[14px] font-medium text-sky-700 underline decoration-sky-200 underline-offset-4 hover:text-sky-900', row.link.label);
    link.href = row.link.href;
    body.append(el('div', '', link));
  }
  if (row.more) {
    body.append(el('details', 'mt-3',
      el('summary', 'inline-flex cursor-pointer text-[14px] font-medium text-slate-600 hover:text-slate-900', row.more.label),
      el('ul', 'mt-2 divide-y divide-slate-100 border-t border-slate-100', ...row.more.rows.map(rowItem))));
  }
  return el('li', 'flex gap-3.5 py-4', badge(row.status, 'mt-0.5 size-6'), body);
}

/** Fills a Result.astro block. */
export function showReport(root: HTMLElement, report: Report) {
  const mark = report.score === undefined
    ? badge(report.status, 'size-11 [&_svg]:size-5')
    : el('span', `grid size-16 shrink-0 place-items-center rounded-full text-[24px] font-medium tracking-tight tabular-nums ${tones[report.status]}`, String(report.score));
  const title = el('p', 'text-[19px] font-medium leading-tight tracking-[-0.02em] text-slate-900 sm:text-[22px]', report.headline);
  if (report.score !== undefined) title.append(el('span', 'sr-only', `. Score ${report.score} out of 100`));
  root.querySelector('[data-head]')!.replaceChildren(el('div', 'flex items-center gap-4', mark,
    el('div', 'min-w-0', title, el('p', 'mt-1 text-[14px] text-slate-500 [overflow-wrap:anywhere]', report.summary))));
  const rows = root.querySelector<HTMLElement>('[data-rows]')!;
  rows.replaceChildren(...report.rows.map(rowItem));
  rows.hidden = false;
  root.querySelector<HTMLElement>('[data-idle]')!.hidden = true;
}

/** One line in place of a report: progress, or what is missing. */
export function showMessage(root: HTMLElement, text: string) {
  root.querySelector('[data-head]')!.replaceChildren(el('p', 'text-[15px] text-slate-600 [overflow-wrap:anywhere]', text));
  root.querySelector<HTMLElement>('[data-rows]')!.hidden = true;
  root.querySelector<HTMLElement>('[data-idle]')!.hidden = true;
}

/** Back to the idle state. */
export function clearReport(root: HTMLElement) {
  root.querySelector('[data-head]')!.replaceChildren();
  root.querySelector<HTMLElement>('[data-rows]')!.hidden = true;
  root.querySelector<HTMLElement>('[data-idle]')!.hidden = false;
}

/** Plain text lines as list items, hiding the list when there are none. */
export function showList(list: HTMLElement, lines: string[]) {
  list.replaceChildren(...lines.map((line) => el('li', '[overflow-wrap:anywhere]', line)));
  list.hidden = !lines.length;
}
