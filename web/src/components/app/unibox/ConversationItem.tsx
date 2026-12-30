// One row in the conversation list.
//
// Three lines and nothing else: sender and time, subject, preview. No avatar,
// so the eye reads down one column of names the way it does in Superhuman or
// Hey. Unread is a dot in the gutter plus weight, which reads from across
// the room without a coloured bar. Labels sit at the end of the subject line
// as small tinted chips; the owning mailbox shows only when the workspace
// has more than one, quietly at the end of the preview.
//
// Triage happens on the row: Archive and a three-dot menu sit where the
// timestamp is, and a right-click opens the same menu at the pointer, so
// clearing a conversation never means opening it first. The row is a div
// rather than a button because those controls nest inside it and nested
// buttons are invalid HTML; each of them stops propagation so acting on a row
// never also opens it.

import React from "react";
import { useParams } from "@tanstack/react-router";
import { useSearchParams } from "@/hooks/useSearchParams";
import { AnimatePresence, motion } from "framer-motion";
import {
    ArchiveIcon,
    ExternalLinkIcon,
    InboxIcon,
    MailCheckIcon,
    MailOpenIcon,
    MegaphoneIcon,
    MoonIcon,
    MoreHorizontalIcon,
    TagIcon,
    TrashIcon,
} from "lucide-react";

import type UniboxEmail from "@/lib/api/models/app/unibox/UniboxEmail";
import { useAppStore } from "@/stores";
import { useResourceViewers } from "@/hooks/PresenceProvider";
import type { ConversationActions } from "@/hooks/useConversationActions";
import { SNOOZE_PRESETS } from "@/lib/unibox/snooze";
import { useAnchoredMenu } from "@/hooks/useAnchoredMenu";
import { ThreadLabelPanel } from "./ThreadLabelMenu";
import {
    PopoverMenu,
    PopoverMenuContent,
    PopoverMenuItem,
    PopoverMenuLabel,
    PopoverMenuSeparator,
    PopoverMenuTrigger,
} from "@/components/ui/popover-menu";
import { cn, labelInk } from "@/lib/utils";
import { nameFromAddr } from "@/lib/helper/emailAddress";
import { Checkbox } from "@/components/ui/checkbox";
import { useScopeReadOnly } from "@/hooks/usePermission";

function relative(d: Date): string {
  const diff = Date.now() - d.getTime();
  const m = Math.floor(diff / 60_000);
  if (m < 1) return "now";
  if (m < 60) return `${m}m`;
  const h = Math.floor(m / 60);
  if (h < 24) return `${h}h`;
  const days = Math.floor(h / 24);
  if (days < 7) return `${days}d`;
  return d.toLocaleDateString(undefined, { month: "short", day: "numeric" });
}

function fromName(s: string): string {
  if (!s) return "Unknown sender";
  return nameFromAddr(s);
}

interface ConversationItemProps {
  email: UniboxEmail;
  campaignName?: string;
  /**
   * The scope the row is being listed in. Archive and Trash offer the way
   * back instead of the way out, and Trash has nowhere further to file to.
   */
  scope?: string;
  /** Ticked. */
  selected?: boolean;
  /**
   * Show the checkbox regardless of hover. The list turns this on while
   * anything is selected, and on touch, where there is no hover to reveal it.
   */
  selecting?: boolean;
  /** Shift extends from the last row ticked, the way a file list does. */
  onToggleSelect?: (threadId: string, next: boolean, extend: boolean) => void;
  /**
   * Every ticked conversation, set while this row is one of several ticked.
   * A right-click on it then acts on all of them, as a file list does.
   */
  selection?: string[];
  /** `selection` reaches past the loaded rows, to the whole view. */
  everything?: boolean;
  /** Called as a right-click starts acting on `selection`. */
  onSelectionDone?: () => void;
  /**
   * Filing, read state and snooze. Passed in rather than taken from the hook
   * here so a long list holds one set of mutations, not one per row.
   */
  actions: ConversationActions;
}

export function ConversationItem({
  email,
  campaignName,
  scope,
  selected = false,
  selecting = false,
  onToggleSelect: toggleSelect,
  selection,
  everything = false,
  onSelectionDone,
  actions,
}: ConversationItemProps) {
  // A restricted member triages only through a role that acts in scope.
  const readOnly = useScopeReadOnly("ACCESS_UNIBOX");
  const onToggleSelect = readOnly ? undefined : toggleSelect;
  const selectedThreadId = useAppStore((s) => s.selectedThreadId);
  const setSelectedThreadId = useAppStore((s) => s.setSelectedThreadId);
  const setSelectedAccountId = useAppStore((s) => s.setSelectedAccountId);
  const accounts = useAppStore((s) => s.emails);

  const threadId = email.thread_id || email.id;
  const isSelected = selectedThreadId === threadId;
  const date = new Date(email.date);
  const unread = !email.is_seen;
  // Snippets are plain text; slice by code point so an emoji at the cut never
  // splits into a replacement character.
  const preview = [...(email.snippet ?? "").replace(/\s+/g, " ")]
    .slice(0, 140)
    .join("");

  const mailbox = accounts.find((a) => a.id === email.account_id);
  const showMailbox = !!mailbox && accounts.length > 1;
  const sender = fromName(email.from);

  const messageCount = email.message_count ?? 1;
  const labels = email.labels ?? [];

  // A teammate already has this conversation open (or is replying):
  // surface it on the row so nobody double-handles the same email.
  const viewers = useResourceViewers(`thread:${threadId}`);
  const replierName = viewers.find((v) => v.action === "replying")?.name;

  const open = () => {
    setSelectedThreadId(threadId);
    setSelectedAccountId(email.account_id ?? null);
  };

  const menu = useAnchoredMenu();

  return (
    <div
      role="button"
      tabIndex={0}
      onClick={open}
      {...(readOnly ? {} : menu.longPressProps)}
      onContextMenu={(e) => {
        if (readOnly) return;
        // React bubbles a right-click inside the portaled menu up to here;
        // that one should leave the menu where it is.
        if (!e.currentTarget.contains(e.target as Node)) {
          e.preventDefault();
          return;
        }
        menu.onContextMenu(e);
      }}
      onKeyDown={(e) => {
        // Only the row itself activates: keydown from a nested control bubbles
        // here, and Enter on the three-dot button must open its menu.
        if (e.target !== e.currentTarget) return;
        if (e.key === "Enter" || e.key === " ") {
          e.preventDefault();
          open();
        }
      }}
      aria-current={isSelected ? "true" : undefined}
      aria-selected={onToggleSelect ? selected : undefined}
      className={cn(
        // The actions overlay the timestamp on a pointer device; on touch they
        // are always shown, so the row reserves the width instead.
        "group relative w-full cursor-pointer text-left pl-3 pr-11 md:pr-4 py-2.5 flex items-start gap-2 transition-colors [@media(any-pointer:coarse)]:select-none [@media(any-pointer:coarse)]:[-webkit-touch-callout:none]",
        selected
          ? "bg-sky-100/60"
          : isSelected
            ? "bg-sky-50"
            : menu.open
              ? "bg-slate-50"
              : "hover:bg-slate-50",
      )}
    >
      {/* Gutter: the tick box, or the unread dot when nothing is being
          selected. One fixed width, so turning selection on never shifts the
          column of names sideways. */}
      <span className="w-4 shrink-0 flex items-center justify-center h-[18px]">
        {onToggleSelect && (
          <Checkbox
            checked={selected}
            aria-label={`Select ${sender}`}
            // The click does the work, not the change: only the click carries
            // shiftKey, and a checkbox has already flipped its own `checked`
            // by the time it is dispatched. Space on a focused box dispatches
            // one too, so the keyboard is covered. onChange is React's price
            // for a controlled input and has nothing to do.
            onClick={(e) => {
              e.stopPropagation();
              onToggleSelect(threadId, e.currentTarget.checked, e.shiftKey);
            }}
            onChange={() => {}}
            className={cn(
              "cursor-pointer",
              selected || selecting
                ? "flex"
                : "hidden md:group-hover:flex md:group-focus-within:flex",
            )}
          />
        )}
        {unread && !selected && (
          <span
            aria-hidden
            className={cn(
              "size-2 rounded-full bg-sky-500",
              selecting ? "hidden" : "block md:group-hover:hidden md:group-focus-within:hidden",
            )}
          />
        )}
      </span>
      <div className="min-w-0 flex-1">
        <div className="flex items-center gap-2 min-w-0 h-[18px]">
          <span
            className={cn(
              "text-[12.5px] truncate min-w-0",
              unread ? "text-slate-900 font-semibold" : "text-slate-700",
            )}
          >
            {sender}
          </span>
          {messageCount > 1 && (
            <span
              className="shrink-0 tabular-nums text-[11px] text-slate-400"
              title={`${messageCount} messages in this conversation`}
            >
              {messageCount}
            </span>
          )}
          {viewers.length > 0 && (
            <span
              className="shrink-0 relative flex size-2"
              title={
                replierName
                  ? `${replierName} is replying`
                  : `${viewers[0].name ?? "A teammate"} is viewing`
              }
            >
              <span
                className={cn(
                  "absolute inline-flex h-full w-full animate-ping rounded-full opacity-60",
                  replierName ? "bg-amber-400" : "bg-emerald-400",
                )}
              />
              <span
                className={cn(
                  "relative inline-flex size-2 rounded-full",
                  replierName ? "bg-amber-500" : "bg-emerald-500",
                )}
              />
            </span>
          )}
          {campaignName && (
            <span
              className="inline-flex items-center gap-1 min-w-0 max-w-[54%] px-1.5 rounded bg-sky-50 text-sky-800 text-[10.5px] leading-4"
              title={`Campaign · ${campaignName}`}
            >
              <MegaphoneIcon aria-hidden className="size-3 shrink-0" />
              <span className="sr-only">Campaign </span>
              <span className="truncate">{campaignName}</span>
            </span>
          )}
          {/* The actions take this corner on hover, so the time steps aside
              there. On touch they sit in the width the row reserved and the
              time keeps its place. */}
          <span
            className={cn(
              "text-[11px] tabular-nums shrink-0 ml-auto",
              campaignName && "md:min-w-[42px] text-right",
              "md:group-hover:invisible md:group-focus-within:invisible",
              unread ? "text-sky-700 font-medium" : "text-slate-400",
            )}
          >
            {relative(date)}
          </span>
        </div>
        <div className="flex items-center gap-1.5 min-w-0 mt-0.5">
          <span
            className={cn(
              "text-[12.5px] truncate min-w-0",
              unread ? "text-slate-900 font-medium" : "text-slate-600",
            )}
          >
            {email.subject || "(no subject)"}
          </span>
          {labels.length > 0 && (
            <span className="ml-auto shrink-0 inline-flex items-center gap-1">
              {labels.slice(0, 2).map((l) => (
                <LabelChip key={l.id} title={l.title} color={l.color} />
              ))}
              {labels.length > 2 && (
                <span
                  className="text-[10px] text-slate-400 tabular-nums"
                  title={labels
                    .slice(2)
                    .map((l) => l.title)
                    .join(", ")}
                >
                  +{labels.length - 2}
                </span>
              )}
            </span>
          )}
        </div>
        <div className="flex items-center gap-2 min-w-0 mt-0.5">
          <span className="text-[11.5px] text-slate-400 truncate min-w-0">
            {preview || "(no preview)"}
          </span>
          {showMailbox && (
            <span
              className="ml-auto shrink-0 max-w-[40%] truncate text-[10.5px] text-slate-300 group-hover:text-slate-400 transition-colors"
              title={mailbox.email}
            >
              {mailbox.email}
            </span>
          )}
        </div>
      </div>

      {!readOnly && (
        <RowActions
          threadId={threadId}
          unread={unread}
          scope={scope}
          actions={actions}
          menu={menu}
          selection={selection}
          everything={everything}
          onSelectionDone={onSelectionDone}
        />
      )}
    </div>
  );
}

// The row's own triage controls: Archive inline, everything else one click
// deeper. Shown on hover from md up and always on touch, where there is no
// hover to reveal them with. The menu is also the row's right-click menu.
function RowActions({
  threadId,
  unread,
  scope,
  actions,
  menu,
  selection,
  everything,
  onSelectionDone,
}: {
  threadId: string;
  unread: boolean;
  scope?: string;
  actions: ConversationActions;
  menu: ReturnType<typeof useAnchoredMenu>;
  selection?: string[];
  everything: boolean;
  onSelectionDone?: () => void;
}) {
  const [mode, setMode] = React.useState<"actions" | "snooze" | "labels">("actions");
  const openThreadId = useAppStore((s) => s.selectedThreadId);
  const setSelectedThreadId = useAppStore((s) => s.setSelectedThreadId);
  const setSelectedAccountId = useAppStore((s) => s.setSelectedAccountId);
  const { scope: urlScope } = useParams({ strict: false });
  const [searchParams] = useSearchParams();

  const filed = scope === "archive" || scope === "trash";
  const snoozedScope = scope === "snoozed";

  // The "…" button acts on its own row; a right-click on a ticked row acts on
  // the whole selection.
  const bulk = menu.fromPointer && selection && selection.length > 1 ? selection : null;
  const targets = bulk ?? [threadId];

  // Anything that takes the conversation out of the list closes it in the
  // reader too, as the reader's own buttons do. Marking it unread has to as
  // well, or the open reader marks it read again straight away.
  const start = (closesReader = true) => {
    if (closesReader && openThreadId && targets.includes(openThreadId)) {
      setSelectedThreadId(null);
      setSelectedAccountId(null);
    }
    if (bulk) onSelectionDone?.();
  };
  const run = (fn: () => void | Promise<void>, closesReader = true) => {
    start(closesReader);
    void fn();
  };

  const openInNewTab = () => {
    const ref = searchParams.get("ref");
    let href = `/app/unibox/${urlScope ?? "inbox"}/${encodeURIComponent(threadId)}`;
    if (ref) href += `?ref=${encodeURIComponent(ref)}`;
    window.open(href, "_blank", "noopener");
  };

  // A submenu replaces the item that opened it, so hand the keyboard to its
  // first item rather than leaving it on the page.
  const focusFirstItem = React.useCallback((el: HTMLDivElement | null) => {
    const active = document.activeElement;
    if (!el || (active && active !== document.body)) return;
    el.querySelector<HTMLElement>('[role="menuitem"]')?.focus({ preventScroll: true });
  }, []);

  const stop = (e: React.MouseEvent) => e.stopPropagation();
  const fade = {
    initial: { opacity: 0 },
    animate: { opacity: 1 },
    exit: { opacity: 0 },
    transition: { duration: 0.12, ease: [0.16, 1, 0.3, 1] as const },
  };

  return (
    <div
      onClick={stop}
      className={cn(
        "absolute right-2 top-1.5 flex items-center gap-0.5 rounded-md bg-inherit",
        "opacity-100 md:opacity-0 md:group-hover:opacity-100 md:group-focus-within:opacity-100",
      )}
    >
      <RowButton
        label={filed ? "Move to inbox" : "Archive"}
        onClick={() => run(() => actions.file([threadId], filed ? "inbox" : "archive"))}
        disabled={actions.filing}
        // Touch gets the menu only: two always-on buttons would crowd the row
        // at the width a phone has.
        className="hidden md:inline-flex"
      >
        {filed ? (
          <InboxIcon className="w-3.5 h-3.5" />
        ) : (
          <ArchiveIcon className="w-3.5 h-3.5" />
        )}
      </RowButton>

      <PopoverMenu
        align="end"
        {...menu.menuProps}
        onOpenChange={(o) => {
          menu.menuProps.onOpenChange(o);
          if (!o) setMode("actions");
        }}
      >
        <PopoverMenuTrigger asChild>
          <button
            type="button"
            aria-label="Conversation actions"
            className="size-6 rounded inline-flex items-center justify-center text-slate-500 hover:text-slate-900 hover:bg-slate-200/70 transition-colors"
          >
            <MoreHorizontalIcon className="w-3.5 h-3.5" />
          </button>
        </PopoverMenuTrigger>
        <PopoverMenuContent className={mode === "labels" ? "p-0" : undefined}>
          <AnimatePresence mode="wait" initial={false}>
            {mode === "snooze" ? (
              <motion.div key="snooze" ref={focusFirstItem} {...fade}>
                <PopoverMenuLabel>Snooze until</PopoverMenuLabel>
                {SNOOZE_PRESETS.map((p) => (
                  <PopoverMenuItem
                    key={p.label}
                    onSelect={() => run(() => actions.snooze(targets, p.until()))}
                  >
                    {p.label}
                  </PopoverMenuItem>
                ))}
                <PopoverMenuSeparator />
                <PopoverMenuItem
                  onSelect={() => setMode("actions")}
                  closeOnSelect={false}
                >
                  Back
                </PopoverMenuItem>
              </motion.div>
            ) : mode === "labels" ? (
              <motion.div key="labels" {...fade}>
                <ThreadLabelPanel threadId={threadId} shortcutHint={false} />
              </motion.div>
            ) : (
              <motion.div key="actions" {...fade}>
                {bulk ? (
                  <>
                    <PopoverMenuLabel>
                      {bulk.length.toLocaleString()} conversations
                    </PopoverMenuLabel>
                    <PopoverMenuItem
                      icon={<MailOpenIcon className="w-3.5 h-3.5" />}
                      onSelect={() => run(() => actions.setSeen(targets, true), false)}
                    >
                      Mark as read
                    </PopoverMenuItem>
                    <PopoverMenuItem
                      icon={<MailCheckIcon className="w-3.5 h-3.5" />}
                      onSelect={() => run(() => actions.setSeen(targets, false))}
                    >
                      Mark as unread
                    </PopoverMenuItem>
                  </>
                ) : (
                  <>
                    <PopoverMenuItem
                      icon={<ExternalLinkIcon className="w-3.5 h-3.5" />}
                      onSelect={openInNewTab}
                    >
                      Open in new tab
                    </PopoverMenuItem>
                    <PopoverMenuSeparator />
                    <PopoverMenuItem
                      icon={
                        unread ? (
                          <MailOpenIcon className="w-3.5 h-3.5" />
                        ) : (
                          <MailCheckIcon className="w-3.5 h-3.5" />
                        )
                      }
                      onSelect={() => run(() => actions.setSeen(targets, unread), !unread)}
                    >
                      {unread ? "Mark as read" : "Mark as unread"}
                    </PopoverMenuItem>
                  </>
                )}
                {snoozedScope ? (
                  <PopoverMenuItem
                    icon={<MoonIcon className="w-3.5 h-3.5" />}
                    onSelect={() => run(() => actions.unsnooze(targets))}
                  >
                    Un-snooze now
                  </PopoverMenuItem>
                ) : (
                  <PopoverMenuItem
                    icon={<MoonIcon className="w-3.5 h-3.5" />}
                    onSelect={() => setMode("snooze")}
                    closeOnSelect={false}
                  >
                    Snooze…
                  </PopoverMenuItem>
                )}
                {!bulk && (
                  <PopoverMenuItem
                    icon={<TagIcon className="w-3.5 h-3.5" />}
                    onSelect={() => setMode("labels")}
                    closeOnSelect={false}
                  >
                    Labels…
                  </PopoverMenuItem>
                )}
                <PopoverMenuSeparator />
                {filed ? (
                  <PopoverMenuItem
                    icon={<InboxIcon className="w-3.5 h-3.5" />}
                    disabled={actions.filing}
                    onSelect={() => run(() => actions.file(targets, "inbox"))}
                  >
                    Move to inbox
                  </PopoverMenuItem>
                ) : (
                  <PopoverMenuItem
                    icon={<ArchiveIcon className="w-3.5 h-3.5" />}
                    disabled={actions.filing}
                    onSelect={() => run(() => actions.file(targets, "archive"))}
                  >
                    Archive
                  </PopoverMenuItem>
                )}
                {scope !== "trash" && (
                  <PopoverMenuItem
                    danger
                    icon={<TrashIcon className="w-3.5 h-3.5" />}
                    disabled={actions.filing}
                    onSelect={() => actions.trashSelection(targets, !!bulk && everything, start)}
                  >
                    Delete
                  </PopoverMenuItem>
                )}
              </motion.div>
            )}
          </AnimatePresence>
        </PopoverMenuContent>
      </PopoverMenu>
    </div>
  );
}

function RowButton({
  label,
  onClick,
  disabled,
  className,
  children,
}: {
  label: string;
  onClick: () => void;
  disabled?: boolean;
  className?: string;
  children: React.ReactNode;
}) {
  return (
    <button
      type="button"
      aria-label={label}
      title={label}
      disabled={disabled}
      onClick={(e) => {
        e.stopPropagation();
        onClick();
      }}
      className={cn(
        "size-6 rounded inline-flex items-center justify-center text-slate-500 hover:text-slate-900 hover:bg-slate-200/70 disabled:opacity-50 transition-colors",
        className,
      )}
    >
      {children}
    </button>
  );
}

function LabelChip({ title, color }: { title: string; color: string }) {
  // The dot carries the colour, the chip carries the name; a solid coloured
  // chip is too loud for a list this dense.
  return (
    <span
      className="inline-flex items-center gap-1 h-4 px-1.5 rounded-sm text-[10px] font-medium overflow-hidden max-w-[110px]"
      style={{
        color: labelInk(color || "#475569"),
        backgroundColor: color ? `${color}14` : "var(--color-slate-100)",
      }}
      title={title}
    >
      <span
        aria-hidden
        className="block size-1.5 rounded-full shrink-0"
        style={{ backgroundColor: color || "#94a3b8" }}
      />
      <span className="truncate">{title}</span>
    </span>
  );
}
