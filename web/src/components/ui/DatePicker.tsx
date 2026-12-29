// DatePicker — the house date field: a themed trigger + the portaled Calendar
// popover, replacing the native <input type="date"> (and its browser-chrome
// calendar) everywhere in the dashboard. Value is a "yyyy-MM-dd" string (the
// same shape the native input used) so it's a drop-in for existing filters.

import React from "react";
import { format, parse, isValid } from "date-fns";
import { CalendarIcon, XIcon } from "lucide-react";

import { cn } from "@/lib/utils";
import Calendar from "@/components/app/Calendar";
import useClickOutside from "@/hooks/useClickOutside";

// Parse "yyyy-MM-dd" as a LOCAL date (avoids the UTC shift new Date("yyyy-MM-dd")
// introduces, which can land the picker a day off in negative-offset timezones).
function parseISODate(v: string): Date | null {
    if (!v) return null;
    const d = parse(v, "yyyy-MM-dd", new Date());
    return isValid(d) ? d : null;
}

export function DatePicker({
    value,
    onChange,
    placeholder = "Any date",
    className,
    clearable = true,
    disabled = false,
    display = "MMM d, yyyy",
    minDate,
    maxDate,
}: {
    /** "yyyy-MM-dd", or "" when unset. */
    value: string;
    onChange: (value: string) => void;
    placeholder?: string;
    className?: string;
    clearable?: boolean;
    disabled?: boolean;
    /** date-fns format for the trigger label. */
    display?: string;
    minDate?: Date;
    maxDate?: Date;
}) {
    const [open, setOpen] = React.useState(false);
    const wrapRef = React.useRef<HTMLDivElement>(null);
    const triggerRef = React.useRef<HTMLButtonElement>(null);
    const selected = parseISODate(value);
    const showClear = clearable && !!value;
    const close = () => {
        setOpen(false);
        triggerRef.current?.focus({ preventScroll: true });
    };

    useClickOutside(open, () => setOpen(false), wrapRef);

    return (
        <div ref={wrapRef} className={cn("relative inline-flex", className)}>
            <button
                ref={triggerRef}
                type="button"
                disabled={disabled}
                aria-expanded={open}
                aria-haspopup="dialog"
                aria-label={selected ? `${placeholder}, ${format(selected, "MMMM d, yyyy")}` : placeholder}
                title={selected ? format(selected, "MMM d, yyyy") : undefined}
                onClick={() => setOpen((o) => !o)}
                className={cn(
                    "h-7 w-full min-w-0 px-2 rounded-md border bg-white inline-flex items-center gap-1.5 text-[12px] transition-colors disabled:opacity-60 disabled:cursor-not-allowed",
                    showClear && "pr-6",
                    open ? "border-sky-400 ring-2 ring-sky-100" : "border-slate-200 hover:border-slate-300",
                )}
            >
                <CalendarIcon className="w-3 h-3 text-slate-400 shrink-0" />
                <span className={cn("truncate flex-1 text-left", selected ? "text-slate-900" : "text-slate-400")}>
                    {selected ? format(selected, display) : placeholder}
                </span>
            </button>
            {showClear && (
                <button
                    type="button"
                    disabled={disabled}
                    aria-label={`Clear ${placeholder.toLowerCase()}`}
                    onClick={(e) => {
                        e.stopPropagation();
                        onChange("");
                        close();
                    }}
                    className="absolute right-0 top-0 h-7 w-6 inline-flex items-center justify-center text-slate-400 hover:text-slate-700 disabled:opacity-60"
                >
                    <XIcon className="w-3 h-3" />
                </button>
            )}
            <Calendar
                date={selected}
                minDate={minDate}
                maxDate={maxDate}
                active={open}
                close={close}
                onSubmit={(d) => onChange(d ? format(d, "yyyy-MM-dd") : "")}
            />
        </div>
    );
}

export default DatePicker;
