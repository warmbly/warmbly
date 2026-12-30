// Filters for the conversation list: a compact popover under the filter
// button, applied on the spot, and a row of chips under the search box that
// shows what is active and removes any of it with one click.
//
// The scope already fixes some of these (the Unread view sets unseen, a
// mailbox view sets accountIds, a label view sets categoryIds), so a control
// the scope owns is not offered: the popover only shows what the user can add
// on top, and the chips only show what the user added. `base` is what the
// scope alone would query; anything different from it is the user's.

import React from "react";
import { ListFilterIcon, SearchIcon, XIcon } from "lucide-react";
import { DatePicker } from "@/components/ui/DatePicker";
import CampaignPicker from "@/components/app/campaigns/CampaignPicker";
import { TextInput } from "@/components/ui/field";
import { CheckSquare } from "@/components/ui/check-square";
import {
  PopoverMenu,
  PopoverMenuContent,
  PopoverMenuTrigger,
} from "@/components/ui/popover-menu";
import { useAppStore } from "@/stores";
import { useUserProfile } from "@/hooks/context/user";
import { cn } from "@/lib/utils";
import type { UniboxSearchParams } from "@/lib/api/models/app/unibox/UniboxSearch";
import { scopesCampaign } from "@/lib/unibox/campaignScope";

type Setter = React.Dispatch<React.SetStateAction<UniboxSearchParams>>;

// ── Dates ─────────────────────────────────────────────────────────

type DatePreset = "any" | "today" | "week" | "month" | "custom";

function startOfDay(d = new Date()): Date {
  const x = new Date(d);
  x.setHours(0, 0, 0, 0);
  return x;
}
function daysAgo(n: number): Date {
  const d = startOfDay();
  d.setDate(d.getDate() - n);
  return d;
}
function sameDay(a?: Date, b?: Date): boolean {
  return !!a && !!b && startOfDay(a).getTime() === startOfDay(b).getTime();
}
function presetOf(since?: Date, until?: Date): DatePreset {
  if (!since && !until) return "any";
  if (until) return "custom";
  if (sameDay(since, daysAgo(0))) return "today";
  if (sameDay(since, daysAgo(6))) return "week";
  if (sameDay(since, daysAgo(29))) return "month";
  return "custom";
}
function sinceForPreset(p: DatePreset): Date | undefined {
  switch (p) {
    case "today":
      return daysAgo(0);
    case "week":
      return daysAgo(6);
    case "month":
      return daysAgo(29);
    default:
      return undefined;
  }
}
function toIso(d?: Date): string {
  if (!d) return "";
  const y = d.getFullYear();
  const m = String(d.getMonth() + 1).padStart(2, "0");
  const day = String(d.getDate()).padStart(2, "0");
  return `${y}-${m}-${day}`;
}
function fromIso(s: string): Date | undefined {
  return s ? new Date(`${s}T00:00:00`) : undefined;
}
function shortDate(d: Date): string {
  const year = d.getFullYear() === new Date().getFullYear() ? undefined : "numeric";
  return d.toLocaleDateString(undefined, { month: "short", day: "numeric", year });
}

// ── What the user added on top of the scope ────────────────────────

function sameIds(a?: string[], b?: string[]): boolean {
  const x = [...(a ?? [])].sort().join(",");
  const y = [...(b ?? [])].sort().join(",");
  return x === y;
}

export interface UserFilters {
  unseen?: boolean;
  since?: Date;
  until?: Date;
  from?: string;
  categoryIds?: string[];
  accountIds?: string[];
  tagId?: string;
  campaignId?: string;
  oldest: boolean;
}

/** The fields where `params` departs from what the scope alone would query. */
export function userFilters(
  params: UniboxSearchParams,
  base: UniboxSearchParams,
): UserFilters {
  const out: UserFilters = { oldest: params.sortBy === "oldest" };
  if (params.unseen !== base.unseen) out.unseen = params.unseen;
  if (!sameDay(params.since, base.since)) out.since = params.since;
  if (!sameDay(params.until, base.until)) out.until = params.until;
  if ((params.from ?? "") !== (base.from ?? "")) out.from = params.from;
  if (params.campaignId !== base.campaignId) out.campaignId = params.campaignId;
  if (!sameIds(params.categoryIds, base.categoryIds)) out.categoryIds = params.categoryIds;
  if (!sameIds(params.accountIds, base.accountIds) || params.tagId !== base.tagId) {
    out.accountIds = params.accountIds;
    out.tagId = params.tagId;
  }
  return out;
}

export function countUserFilters(
  params: UniboxSearchParams,
  base: UniboxSearchParams,
): number {
  const u = userFilters(params, base);
  let n = 0;
  if (u.unseen !== undefined) n++;
  if (u.since || u.until) n++;
  if (u.from) n++;
  if (u.campaignId) n++;
  if (u.categoryIds && u.categoryIds.length > 0) n++;
  if (u.tagId || (u.accountIds && u.accountIds.length > 0)) n++;
  return n;
}

// ── The button and its popover ─────────────────────────────────────

export function UniboxFilterButton({
  params,
  base,
  campaignNames,
  setParams,
  open,
  onOpenChange,
}: {
  params: UniboxSearchParams;
  base: UniboxSearchParams;
  campaignNames?: ReadonlyMap<string, string>;
  setParams: Setter;
  open: boolean;
  onOpenChange: (o: boolean) => void;
}) {
  const active = countUserFilters(params, base) + Number(params.sortBy === "oldest");
  return (
    <PopoverMenu align="end" open={open} onOpenChange={onOpenChange}>
      <PopoverMenuTrigger asChild>
        <button
          type="button"
          className={cn(
            "relative size-7 rounded-md inline-flex items-center justify-center transition-colors shrink-0",
            open || active > 0
              ? "text-sky-700 bg-sky-50 hover:bg-sky-100"
              : "text-slate-500 hover:text-slate-900 hover:bg-slate-100",
          )}
          aria-label={active > 0 ? `Filters (${active} active)` : "Filters"}
        >
          <ListFilterIcon className="w-4 h-4" />
          {active > 0 && (
            <span
              aria-hidden
              className="absolute top-1 right-1 size-1.5 rounded-full bg-sky-500 ring-2 ring-white"
            />
          )}
        </button>
      </PopoverMenuTrigger>
      <PopoverMenuContent role="dialog" aria-label="Filters" minWidth={300} className="p-0 w-[340px]">
        <FilterPanel params={params} base={base} campaignNames={campaignNames} setParams={setParams} active={active} />
      </PopoverMenuContent>
    </PopoverMenu>
  );
}

function FilterPanel({
  params,
  base,
  campaignNames,
  setParams,
  active,
}: {
  params: UniboxSearchParams;
  base: UniboxSearchParams;
  campaignNames?: ReadonlyMap<string, string>;
  setParams: Setter;
  active: number;
}) {
  const accounts = useAppStore((s) => s.emails);
  const { user } = useUserProfile();
  const categories = React.useMemo(
    () => [...(user.categories ?? [])].sort((a, b) => a.position - b.position),
    [user.categories],
  );
  const tags = user.tags ?? [];

  // What the scope owns is not offered here.
  const canReadState = base.unseen === undefined;
  const canDates = !base.since && !base.until;
  const canLabels = !base.categoryIds;
  const canMailboxes = !base.accountIds && !base.tagId && accounts.length > 1;

  const preset = params.datePreset ?? presetOf(params.since, params.until);
  const [customOpen, setCustomOpen] = React.useState(preset === "custom");
  const showCustom = customOpen || preset === "custom";

  const pickPreset = (p: DatePreset) => {
    if (p === "custom") {
      setCustomOpen(true);
      return;
    }
    setCustomOpen(false);
    setParams((s) => ({ ...s, since: sinceForPreset(p), until: undefined, datePreset: p === "any" ? undefined : p }));
  };

  const selectedCategories = new Set(params.categoryIds ?? []);
  const toggleCategory = (id: string) =>
    setParams((s) => {
      const next = new Set(s.categoryIds ?? []);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return { ...s, categoryIds: next.size ? Array.from(next) : undefined };
    });

  // A picked tag shows its mailboxes ticked, and editing them starts from that set.
  const tagMembers = (tagId: string | undefined) =>
    tagId ? accounts.filter((a) => (a.tags ?? []).includes(tagId)).map((a) => a.id) : [];
  const selectedAccounts = new Set(params.tagId ? tagMembers(params.tagId) : (params.accountIds ?? []));
  const toggleAccount = (id: string) =>
    setParams((s) => {
      const next = new Set(s.tagId ? tagMembers(s.tagId) : (s.accountIds ?? []));
      if (next.has(id)) next.delete(id);
      else next.add(id);
      // A hand-picked set is no longer "the tag".
      return { ...s, accountIds: next.size ? Array.from(next) : undefined, tagId: undefined };
    });
  const pickTag = (tagId: string) =>
    setParams((s) => {
      if (s.tagId === tagId) return { ...s, accountIds: undefined, tagId: undefined };
      return { ...s, accountIds: undefined, tagId };
    });

  const clear = () => {
    setCustomOpen(false);
    setParams({ ...base, sortBy: "newest" });
  };

  return (
    <div className="text-[12.5px]">
      <div className="h-10 px-3.5 flex items-center border-b border-slate-100">
        <span className="font-semibold text-slate-900">Filters</span>
        {active > 0 && (
          <button
            type="button"
            onClick={clear}
            className="ml-auto h-6 px-1.5 -mr-1.5 rounded text-[11.5px] text-slate-500 hover:text-slate-900 hover:bg-slate-100 transition-colors"
          >
            Clear all
          </button>
        )}
      </div>

      <div className="px-3.5 py-2.5 space-y-3">
        {canReadState && (
          <Row label="Show">
            <Segmented<boolean | undefined>
              value={params.unseen}
              onChange={(v) => setParams((s) => ({ ...s, unseen: v }))}
              options={[
                { id: undefined, label: "All" },
                { id: true, label: "Unread" },
                { id: false, label: "Read" },
              ]}
            />
          </Row>
        )}

        {canDates && (
          <Row label="Date">
            <div className="space-y-1.5">
              <Segmented<DatePreset>
                value={showCustom ? "custom" : preset}
                onChange={pickPreset}
                options={[
                  { id: "any", label: "Any" },
                  { id: "today", label: "Today" },
                  { id: "week", label: "7d" },
                  { id: "month", label: "30d" },
                  { id: "custom", label: "Custom" },
                ]}
              />
              {showCustom && (
                <div className="flex items-center gap-1.5">
                  <DatePicker
                    value={toIso(params.since)}
                    maxDate={params.until}
                    onChange={(v) => setParams((s) => ({ ...s, since: fromIso(v), datePreset: "custom" }))}
                    placeholder="From"
                    display="MMM d"
                    className="flex-1 min-w-0"
                  />
                  <span className="text-slate-300">to</span>
                  <DatePicker
                    value={toIso(params.until)}
                    minDate={params.since}
                    onChange={(v) => setParams((s) => ({ ...s, until: fromIso(v), datePreset: "custom" }))}
                    placeholder="Until"
                    display="MMM d"
                    className="flex-1 min-w-0"
                  />
                </div>
              )}
            </div>
          </Row>
        )}

        <Row label="From">
          <TextInput
            value={params.from ?? ""}
            onChange={(from) => setParams((s) => ({ ...s, from: from || undefined }))}
            placeholder="Name or address"
            className="w-full"
          />
        </Row>

        {campaignNames && !scopesCampaign(base) && (
          <Row label="Campaign">
            <CampaignPicker
              campaignId={params.campaignId ?? null}
              campaignName={campaignNames.get(params.campaignId ?? "") ?? ""}
              noneLabel="All campaigns"
              className="w-full justify-between"
              onChange={(id) => setParams((s) => ({ ...s, campaignId: id ?? undefined }))}
            />
          </Row>
        )}

        {canLabels && categories.length > 0 && (
          <Row label="Labels" top>
            <div className="flex flex-wrap gap-1">
              {categories.map((c) => (
                <Chip
                  key={c.id}
                  label={c.title}
                  color={c.color}
                  selected={selectedCategories.has(c.id)}
                  onClick={() => toggleCategory(c.id)}
                />
              ))}
            </div>
          </Row>
        )}

        {canMailboxes && (
          <Row label="Mailbox" top>
            <div className="space-y-1.5">
              {tags.length > 0 && (
                <div className="flex flex-wrap gap-1">
                  {tags.map((t) => (
                    <Chip
                      key={t.id}
                      label={t.title}
                      color={t.color}
                      selected={params.tagId === t.id}
                      onClick={() => pickTag(t.id)}
                    />
                  ))}
                </div>
              )}
              <MailboxChecklist accounts={accounts} selected={selectedAccounts} onToggle={toggleAccount} />
            </div>
          </Row>
        )}

        <Row label="Sort">
          <Segmented<"newest" | "oldest">
            value={params.sortBy ?? "newest"}
            onChange={(v) => setParams((s) => ({ ...s, sortBy: v }))}
            options={[
              { id: "newest", label: "Newest first" },
              { id: "oldest", label: "Oldest first" },
            ]}
          />
        </Row>
      </div>
    </div>
  );
}

// ── Active chips under the search box ──────────────────────────────

export function UniboxFilterChips({
  params,
  base,
  campaignNames,
  setParams,
  onOpen,
}: {
  params: UniboxSearchParams;
  base: UniboxSearchParams;
  campaignNames?: ReadonlyMap<string, string>;
  setParams: Setter;
  onOpen: () => void;
}) {
  const accounts = useAppStore((s) => s.emails);
  const { user } = useUserProfile();
  const u = userFilters(params, base);

  const chips: { key: string; label: string; remove: () => void }[] = [];

  if (u.oldest) {
    chips.push({
      key: "sort",
      label: "Oldest first",
      remove: () => setParams((s) => ({ ...s, sortBy: "newest" })),
    });
  }
  if (u.unseen !== undefined) {
    chips.push({
      key: "unseen",
      label: u.unseen ? "Unread" : "Read",
      remove: () => setParams((s) => ({ ...s, unseen: base.unseen })),
    });
  }
  if (u.since || u.until) {
    const p = params.datePreset ?? presetOf(u.since, u.until);
    const label =
      p === "today"
        ? "Today"
        : p === "week"
          ? "Last 7 days"
          : p === "month"
            ? "Last 30 days"
            : u.since && u.until
              ? `${shortDate(u.since)} to ${shortDate(u.until)}`
              : u.since
                ? `Since ${shortDate(u.since)}`
                : `Until ${shortDate(u.until!)}`;
    chips.push({
      key: "date",
      label,
      remove: () => setParams((s) => ({ ...s, since: base.since, until: base.until, datePreset: undefined })),
    });
  }
  if (u.from) {
    chips.push({
      key: "from",
      label: `From ${u.from}`,
      remove: () => setParams((s) => ({ ...s, from: base.from })),
    });
  }
  if (u.campaignId) {
    const name = campaignNames?.get(u.campaignId);
    chips.push({
      key: "campaign",
      label: name ? `Campaign · ${name}` : "Selected campaign",
      remove: () => setParams((s) => ({ ...s, campaignId: base.campaignId })),
    });
  }
  if (u.categoryIds && u.categoryIds.length > 0) {
    const titles = u.categoryIds
      .map((id) => (user.categories ?? []).find((c) => c.id === id)?.title ?? "Unavailable label");
    chips.push({
      key: "labels",
      label: titles.length <= 2 ? titles.join(", ") : `${titles.slice(0, 2).join(", ")} +${titles.length - 2}`,
      remove: () => setParams((s) => ({ ...s, categoryIds: base.categoryIds })),
    });
  }
  if (u.tagId || (u.accountIds && u.accountIds.length > 0)) {
    const tag = u.tagId ? (user.tags ?? []).find((t) => t.id === u.tagId) : undefined;
    const label = tag
      ? `Tag ${tag.title}`
      : u.tagId
        ? "Unavailable tag"
      : u.accountIds?.length === 1
        ? (accounts.find((a) => a.id === u.accountIds![0])?.email ?? "1 mailbox")
        : `${u.accountIds?.length ?? 0} mailboxes`;
    chips.push({
      key: "accounts",
      label,
      remove: () =>
        setParams((s) => ({ ...s, accountIds: base.accountIds, tagId: base.tagId })),
    });
  }

  if (chips.length === 0) return null;

  return (
    <div className="flex flex-wrap items-center gap-1 pt-1.5">
      {chips.map((c) => (
        <span
          key={c.key}
          className="inline-flex items-center h-6 pl-2 pr-0.5 rounded-md bg-sky-50 text-sky-800 text-[11.5px] font-medium max-w-full"
        >
          <button
            type="button"
            onClick={onOpen}
            className="min-w-0 truncate hover:text-sky-900"
            title={`Edit filters · ${c.label}`}
          >
            {c.label}
          </button>
          <button
            type="button"
            onClick={c.remove}
            aria-label={`Remove filter ${c.label}`}
            className="ml-0.5 size-5 shrink-0 rounded inline-flex items-center justify-center text-sky-500 hover:text-sky-900 hover:bg-sky-100 transition-colors"
          >
            <XIcon className="w-3 h-3" />
          </button>
        </span>
      ))}
      {chips.length > 1 && (
        <button
          type="button"
          onClick={() => setParams({ ...base, sortBy: "newest" })}
          className="h-6 px-1.5 rounded text-[11.5px] text-slate-500 hover:text-slate-900 hover:bg-slate-100 transition-colors"
        >
          Clear
        </button>
      )}
    </div>
  );
}

// ── Bits ───────────────────────────────────────────────────────────

function Row({
  label,
  top,
  children,
}: {
  label: string;
  top?: boolean;
  children: React.ReactNode;
}) {
  return (
    <div className={cn("flex gap-3 max-[360px]:flex-col max-[360px]:gap-1 max-[360px]:items-stretch", top ? "items-start" : "items-center")}>
      <span className={cn("w-[60px] shrink-0 text-[11.5px] text-slate-500", top && "pt-1")}>
        {label}
      </span>
      <div className="flex-1 min-w-0">{children}</div>
    </div>
  );
}

function Segmented<T extends string | boolean | undefined>({
  value,
  onChange,
  options,
}: {
  value: T;
  onChange: (v: T) => void;
  options: { id: T; label: string }[];
}) {
  return (
    <div className="inline-flex w-full flex-wrap items-stretch rounded-md bg-slate-100 p-0.5">
      {options.map((o) => {
        const on = value === o.id;
        return (
          <button
            key={String(o.id)}
            type="button"
            onClick={() => onChange(o.id)}
            aria-pressed={on}
            className={cn(
              "flex-auto h-6 px-1 rounded text-[11.5px] font-medium transition-colors whitespace-nowrap",
              on
                ? "bg-white text-slate-900 shadow-[0_1px_2px_rgba(15,23,42,0.08)]"
                : "text-slate-500 hover:text-slate-800",
            )}
          >
            {o.label}
          </button>
        );
      })}
    </div>
  );
}

function Chip({
  label,
  color,
  selected,
  onClick,
}: {
  label: string;
  color?: string;
  selected: boolean;
  onClick: () => void;
}) {
  return (
    <button
      type="button"
      onClick={onClick}
      aria-pressed={selected}
      className={cn(
        "h-6 pl-1.5 pr-2 rounded-md inline-flex items-center gap-1.5 text-[11.5px] font-medium border transition-colors max-w-full",
        selected
          ? "bg-sky-50 border-sky-200 text-sky-800"
          : "bg-white border-slate-200 text-slate-600 hover:border-slate-300 hover:text-slate-900",
      )}
    >
      <span
        aria-hidden
        className="size-2 rounded-full shrink-0"
        style={{ backgroundColor: color || "#94a3b8" }}
      />
      <span className="truncate">{label}</span>
    </button>
  );
}

// Rows drawn at once; past this the search narrows them, so a workspace with
// hundreds of mailboxes never mounts hundreds of buttons in the popover.
const MAILBOX_ROWS_SHOWN = 100;

function MailboxChecklist({
  accounts,
  selected,
  onToggle,
}: {
  accounts: { id: string; email: string; name?: string }[];
  selected: ReadonlySet<string>;
  onToggle: (id: string) => void;
}) {
  const [query, setQuery] = React.useState("");
  const q = query.trim().toLowerCase();
  const matches = React.useMemo(
    () =>
      q
        ? accounts.filter((a) => a.email.toLowerCase().includes(q) || (a.name ?? "").toLowerCase().includes(q))
        : accounts,
    [accounts, q],
  );
  const shown = matches.slice(0, MAILBOX_ROWS_SHOWN);
  return (
    <div className="rounded-md border border-slate-200 overflow-hidden">
      <div className="h-7 px-2 flex items-center gap-1.5 border-b border-slate-200">
        <SearchIcon className="w-3 h-3 text-slate-400 shrink-0" />
        <input
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          placeholder={`Search ${accounts.length} mailboxes`}
          aria-label="Search mailboxes"
          className="flex-1 min-w-0 h-full bg-transparent text-[12px] text-slate-900 placeholder:text-slate-400 outline-none"
        />
        {selected.size > 0 && (
          <span className="text-[11px] tabular-nums text-slate-400 shrink-0">{selected.size} picked</span>
        )}
      </div>
      <div className="max-h-44 overflow-y-auto py-0.5">
        {shown.length === 0 && (
          <div className="px-2.5 py-3 text-[11.5px] text-slate-400 text-center">No matches.</div>
        )}
        {shown.map((a) => {
          const on = selected.has(a.id);
          return (
            <button
              key={a.id}
              type="button"
              onClick={() => onToggle(a.id)}
              className="w-full h-7 px-2 flex items-center gap-2 text-left hover:bg-slate-50 transition-colors"
            >
              <CheckSquare checked={on} tone="sky" />
              <span className={cn("truncate text-[12px]", on ? "text-slate-900" : "text-slate-600")}>
                {a.email}
              </span>
            </button>
          );
        })}
        {matches.length > shown.length && (
          <div className="px-2.5 py-1.5 text-[11px] text-slate-400">
            {matches.length - shown.length} more. Search to narrow the list.
          </div>
        )}
      </div>
    </div>
  );
}
