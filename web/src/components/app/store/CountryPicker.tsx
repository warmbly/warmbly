// A country picked by name (searched by name, ISO code or a common alias such as UK or USA) and kept as its ISO code.
import React from "react";
import { CheckIcon, ChevronDownIcon } from "lucide-react";
import { PopoverMenu, PopoverMenuContent, PopoverMenuTrigger } from "@/components/ui/popover-menu";
import { countryName, normalizeCountry, searchCountries } from "@/lib/buy/registrant";
import { cn } from "@/lib/utils";

export default function CountryPicker({ id, value, onChange, invalid }: { id?: string; value: string; onChange: (code: string) => void; invalid?: boolean }) {
    const [open, setOpen] = React.useState(false);
    const [query, setQuery] = React.useState("");
    const list = React.useRef<HTMLDivElement>(null);
    const code = normalizeCountry(value);
    const found = React.useMemo(() => searchCountries(query), [query]);
    React.useEffect(() => {
        if (!open) setQuery("");
    }, [open]);
    const pick = (c: string) => {
        onChange(c);
        setOpen(false);
    };
    return (
        <PopoverMenu open={open} onOpenChange={setOpen}>
            <PopoverMenuTrigger asChild>
                <button
                    id={id}
                    type="button"
                    aria-haspopup="menu"
                    aria-invalid={invalid || undefined}
                    className={cn(
                        "h-7 w-full px-2.5 rounded-md border bg-white text-[16px] md:text-[12.5px] flex items-center gap-1.5 transition-colors outline-none focus-visible:ring-2",
                        invalid ? "border-red-300 focus-visible:border-red-400 focus-visible:ring-red-100" : "border-slate-200 hover:border-slate-300 focus-visible:border-sky-400 focus-visible:ring-sky-100",
                    )}
                >
                    <span className={cn("truncate flex-1 text-left", code ? "text-slate-900" : "text-slate-400")}>{code ? countryName(code) : "Choose a country"}</span>
                    <ChevronDownIcon className="w-3 h-3 text-slate-400 shrink-0" />
                </button>
            </PopoverMenuTrigger>
            <PopoverMenuContent matchTriggerWidth minWidth={240} className="py-0" aria-label="Countries">
                <div className="px-2 py-1.5 border-b border-slate-200">
                    <input
                        value={query}
                        onChange={(e) => setQuery(e.target.value)}
                        onKeyDown={(e) => {
                            if (e.key === "Enter" && found[0]) {
                                e.preventDefault();
                                pick(found[0].code);
                            } else if (e.key === "ArrowDown") {
                                e.preventDefault();
                                list.current?.querySelector<HTMLElement>('[role="menuitem"]')?.focus();
                            }
                        }}
                        placeholder="Search countries"
                        aria-label="Search countries"
                        autoFocus
                        className="w-full h-5 bg-transparent text-[16px] md:text-[12px] text-slate-900 placeholder:text-slate-400 outline-none"
                    />
                </div>
                <div ref={list} className="max-h-64 overflow-y-auto py-1">
                    {found.length === 0 && <div className="px-3 py-3 text-[11.5px] text-slate-400 text-center">No country matches.</div>}
                    {found.map((o) => {
                        const active = o.code === code;
                        return (
                            <button
                                key={o.code}
                                type="button"
                                role="menuitem"
                                onClick={() => pick(o.code)}
                                className={cn(
                                    "w-full px-2.5 min-h-7 py-1 flex items-center gap-2 text-left text-[12px] hover:bg-slate-50 focus:bg-slate-50 outline-none transition-colors",
                                    active ? "text-slate-900 font-medium" : "text-slate-700 hover:text-slate-900",
                                )}
                            >
                                <span className="min-w-0 flex-1 truncate">{o.name}</span>
                                <span className="text-[10.5px] text-slate-400 font-mono shrink-0">{o.code}</span>
                                {active && <CheckIcon className="w-3 h-3 text-sky-600 shrink-0" />}
                            </button>
                        );
                    })}
                </div>
            </PopoverMenuContent>
        </PopoverMenu>
    );
}
