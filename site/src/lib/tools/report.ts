/** What every checker returns, drawn by render.ts. */
export type Status = 'ok' | 'warn' | 'fail' | 'info';

export interface Row {
  status: Status;
  /** Part of this check could not be completed, so it cannot count as a clean result. */
  unchecked?: boolean;
  title: string;
  detail?: string;
  /** Raw values, one per line in a monospace block. */
  code?: string[];
  /** Label and value pairs. */
  facts?: [string, string][];
  /** The concrete next step. */
  fix?: string;
  link?: { href: string; label: string };
  /** Further findings, folded under this one. */
  more?: { label: string; rows: Row[] };
}

export interface Report {
  status: Status;
  headline: string;
  summary: string;
  score?: number;
  rows: Row[];
}

const order: Status[] = ['fail', 'warn', 'info', 'ok'];

/** The most serious status in a list of rows. */
export const worst = (rows: Row[]): Status => order.find((s) => rows.some((r) => r.status === s)) ?? 'ok';

export const plural = (n: number, one: string, many = `${one}s`) => `${n.toLocaleString('en-US')} ${n === 1 ? one : many}`;
