import { AnimatePresence, motion } from "framer-motion";
import React from "react";
import { createPortal } from "react-dom";
import {
  format,
  addMonths,
  subMonths,
  startOfMonth,
  endOfMonth,
  startOfWeek,
  endOfWeek,
  eachDayOfInterval,
  isSameMonth,
  isSameDay,
  isToday,
  isBefore,
  isAfter,
  startOfDay,
} from "date-fns";
import { ChevronLeftIcon, ChevronRightIcon } from "lucide-react";
import { PopoverLayer } from "@/components/ui/popover-layer";
import { useAnchoredFloating } from "@/hooks/useAnchoredFloating";

export default function Calendar({
  date,
  active,
  close,
  onSubmit,
  minDate,
  maxDate,
}: {
  date: null | Date,
  active: boolean,
  close: () => void;
  onSubmit: (d: Date | null) => void,
  /** Days before this date render disabled (compared at day granularity). */
  minDate?: Date,
  maxDate?: Date,
}) {
  const layer = React.useContext(PopoverLayer);
  const [month, setCurrentMonth] = React.useState<Date | null>(null);
  if (!active && month) setCurrentMonth(null);
  const today = startOfDay(new Date());
  const first = minDate && startOfDay(minDate);
  const last = maxDate && startOfDay(maxDate);
  const isDisabled = (day: Date) => !!((first && isBefore(day, first)) || (last && isAfter(day, last)));
  const initialDay = first && isBefore(today, first) ? first : last && isAfter(today, last) ? last : today;
  const currentMonth = month ?? (date && !isDisabled(date) ? date : initialDay);
  const { setReference, setFloating, floatingStyle } = useAnchoredFloating(active, {
    gap: 8,
    maxHeight: true,
    follow: true,
  });
  const anchorRef = React.useCallback((el: HTMLSpanElement | null) => {
    setReference(el?.parentElement ?? null);
  }, [setReference]);
  const panelRef = React.useRef<HTMLDivElement>(null);
  const attachPanel = React.useCallback((el: HTMLDivElement | null) => {
    panelRef.current = el;
    setFloating(el);
  }, [setFloating]);

  React.useLayoutEffect(() => {
    if (!active || floatingStyle.visibility !== "visible") return;
    const panel = panelRef.current;
    const day = panel?.querySelector<HTMLButtonElement>('button[aria-pressed="true"]:enabled')
      ?? panel?.querySelector<HTMLButtonElement>('button[aria-current="date"]:enabled')
      ?? panel?.querySelector<HTMLButtonElement>('button[aria-pressed]:enabled');
    (day ?? panel)?.focus({ preventScroll: true });
  }, [active, floatingStyle.visibility]);

  const handleDateSelect = (d: Date) => {
    onSubmit(d);
    close();
  };

  const generateCalendarDays = () => {
    const monthStart = startOfMonth(currentMonth);
    const monthEnd = endOfMonth(currentMonth);

    const calendarStart = startOfWeek(monthStart, { weekStartsOn: 1 });
    const calendarEnd = endOfWeek(monthEnd, { weekStartsOn: 1 });

    return eachDayOfInterval({ start: calendarStart, end: calendarEnd });
  };

  const calendarDays = active ? generateCalendarDays() : [];
  return (
    <>
      <span ref={anchorRef} className="hidden" aria-hidden="true" />
      {typeof document !== "undefined" &&
        createPortal(
          <AnimatePresence>
            {active && (
              <motion.div
                ref={attachPanel}
                role="dialog"
                aria-label="Choose date"
                tabIndex={-1}
                initial={{ opacity: 0 }}
                animate={{ opacity: 1 }}
                exit={{ opacity: 0 }}
                transition={{ duration: 0.12 }}
                style={{ ...floatingStyle, zIndex: layer }}
                onMouseDown={(e) => e.stopPropagation()}
                onClick={(e) => e.stopPropagation()}
                data-floating="true"
                className="w-[264px] max-w-[calc(100vw-16px)] bg-white border border-slate-200 rounded-lg shadow-[0_12px_32px_-8px_rgba(15,23,42,0.18),0_2px_8px_-4px_rgba(15,23,42,0.10)] overflow-y-auto overscroll-contain"
              >
                {/* month header */}
                <div className="flex items-center justify-between px-3 h-11 border-b border-slate-200/70">
                  <button
                    type="button"
                    aria-label="Previous month"
                    disabled={!!first && !isAfter(startOfMonth(currentMonth), first)}
                    onClick={() => setCurrentMonth(subMonths(currentMonth, 1))}
                    className="size-7 rounded-md inline-flex items-center justify-center text-slate-500 enabled:hover:text-slate-900 enabled:hover:bg-slate-100 disabled:text-slate-300 transition-colors"
                  >
                    <ChevronLeftIcon className="w-4 h-4" />
                  </button>
                  <span aria-live="polite" className="text-[12.5px] font-medium text-slate-900 tabular-nums">
                    {format(currentMonth, "MMMM yyyy")}
                  </span>
                  <button
                    type="button"
                    aria-label="Next month"
                    disabled={!!last && !isBefore(endOfMonth(currentMonth), last)}
                    onClick={() => setCurrentMonth(addMonths(currentMonth, 1))}
                    className="size-7 rounded-md inline-flex items-center justify-center text-slate-500 enabled:hover:text-slate-900 enabled:hover:bg-slate-100 disabled:text-slate-300 transition-colors"
                  >
                    <ChevronRightIcon className="w-4 h-4" />
                  </button>
                </div>

                <div className="p-3">
                  {/* weekday labels */}
                  <div className="grid grid-cols-7 gap-1 mb-1">
                    {["Mo", "Tu", "We", "Th", "Fr", "Sa", "Su"].map((day) => (
                      <div
                        key={day}
                        className="text-center text-[10px] font-medium uppercase tracking-[0.06em] text-slate-400 py-1"
                      >
                        {day}
                      </div>
                    ))}
                  </div>

                  {/* day grid */}
                  <div className="grid grid-cols-7 gap-1">
                    {calendarDays.map((day) => {
                      const isSelected = date && isSameDay(day, date);
                      const isCurrentDay = isToday(day);
                      const isCurrentMonth = isSameMonth(day, currentMonth);
                      const disabled = isDisabled(day);

                      return (
                        <button
                          key={day.toString()}
                          type="button"
                          aria-label={format(day, "MMMM d, yyyy")}
                          aria-pressed={!!isSelected}
                          aria-current={isCurrentDay ? "date" : undefined}
                          disabled={disabled}
                          onClick={() => handleDateSelect(day)}
                          className={`aspect-square w-full inline-flex items-center justify-center text-[12px] rounded-md transition-colors ${
                            disabled
                              ? "text-slate-300 cursor-not-allowed"
                              : isSelected
                                ? "bg-sky-600 text-white font-medium"
                                : isCurrentDay
                                  ? "bg-sky-50 text-sky-700 font-medium hover:bg-sky-100"
                                  : isCurrentMonth
                                    ? "text-slate-700 hover:bg-slate-100"
                                    : "text-slate-300 hover:bg-slate-50"
                          }`}
                        >
                          {format(day, "d")}
                        </button>
                      );
                    })}
                  </div>
                </div>

                {/* footer: clear + today */}
                <div className="flex items-center justify-between px-3 h-9 border-t border-slate-200/70">
                  <button
                    type="button"
                    onClick={() => {
                      onSubmit(null);
                      close();
                    }}
                    className="text-[11.5px] text-slate-500 hover:text-slate-900 transition-colors"
                  >
                    Clear
                  </button>
                  <button
                    type="button"
                    disabled={isDisabled(today)}
                    onClick={() => handleDateSelect(new Date())}
                    className="text-[11.5px] font-medium text-sky-600 hover:text-sky-700 disabled:text-slate-300 transition-colors"
                  >
                    Today
                  </button>
                </div>
              </motion.div>
            )}
          </AnimatePresence>,
          document.body,
        )}
    </>
  );
}
