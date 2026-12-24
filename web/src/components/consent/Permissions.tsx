import type { ReactNode } from "react";
import { ChevronRightIcon, XIcon, type LucideIcon } from "lucide-react";
import { Dialog, DialogClose, DialogContent, DialogDescription, DialogTitle, DialogTrigger } from "@/components/ui/dialog";
import { cn } from "@/lib/utils";

export interface Permission {
    scopes: string[];
    title: string;
    description?: string;
    icon: LucideIcon;
}

export function PermissionList({ rows, detailed = false }: { rows: Permission[]; detailed?: boolean }) {
    if (!rows.length) return null;
    return (
        <ul className={detailed ? "space-y-4" : "divide-y divide-slate-200"}>
            {rows.map(({ scopes, title, description, icon: Icon }) => (
                <li key={scopes[0]} className={cn("flex items-start gap-3 sm:gap-3.5", !detailed && (description ? "py-3.5 md:py-[17px]" : "py-2.5"))}>
                    <Icon aria-hidden className="mt-px size-[19px] shrink-0 text-slate-600" strokeWidth={1.75} />
                    <div className="min-w-0">
                        <h3 className="text-sm leading-[1.4] font-semibold text-slate-800 first-letter:uppercase">{title}</h3>
                        {description && <p className="mt-0.5 text-[13.5px] leading-normal text-pretty text-slate-600">{description}</p>}
                        {detailed && (
                            <div className="mt-2 flex flex-wrap gap-x-2 gap-y-1">
                                {scopes.map((scope) => (
                                    <code key={scope} className="rounded border border-slate-200 bg-slate-50 px-1 py-px text-[11.5px] text-slate-700">{scope}</code>
                                ))}
                            </div>
                        )}
                    </div>
                </li>
            ))}
        </ul>
    );
}

export function WithheldPermissions({ scopes, detailed = false }: { scopes: string[]; detailed?: boolean }) {
    if (!scopes.length) return null;
    return (
        <section className="mt-4 border-t border-slate-200 pt-4 text-[13px] text-slate-600">
            <h3 className="text-sm font-semibold text-slate-800">Not included</h3>
            <p className="mt-1">Your role in this workspace doesn’t include these permissions.</p>
            <ul className="mt-2 list-disc space-y-1 pl-5">
                {scopes.map((scope) => (
                    <li key={scope} className="first-letter:uppercase">
                        {scope.replaceAll("_", " ")} {detailed && <code className="text-xs">({scope})</code>}
                    </li>
                ))}
            </ul>
        </section>
    );
}

/** The "Requested access" heading, with every permission behind its count. */
export function RequestedAccessHeading({ title = "Requested access", count, children, footer }: { title?: string; count: number; children: ReactNode; footer: ReactNode }) {
    return (
        <div className="flex flex-wrap items-center justify-between gap-x-2 md:mb-1.5">
            <h2 id="requested-access" className="text-[17px] font-semibold tracking-tight sm:text-[19px] md:text-[21px]">{title}</h2>
            <Dialog>
                <DialogTrigger className="inline-flex min-h-9 items-center gap-0.5 rounded text-[12.5px] font-medium text-sky-700 hover:underline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-sky-600">
                    {count} {count === 1 ? "permission" : "permissions"}
                    <ChevronRightIcon aria-hidden className="size-3.5" />
                </DialogTrigger>
                <DialogContent showCloseButton={false} className="max-h-[85dvh] min-w-0 gap-4 overflow-y-auto rounded-2xl bg-white p-5 font-sans text-slate-900 [overflow-wrap:anywhere] sm:max-w-[436px] sm:p-6">
                    <div className="flex items-center justify-between gap-2">
                        <DialogTitle>{count === 1 ? "Requested permission" : `All ${count} permissions`}</DialogTitle>
                        <DialogClose aria-label="Close" className="-my-2 -mr-2 rounded-lg p-2 text-slate-600 hover:bg-slate-100 focus-visible:outline-2 focus-visible:outline-sky-600">
                            <XIcon className="size-5" />
                        </DialogClose>
                    </div>
                    {children}
                    <DialogDescription className="border-t border-slate-200 pt-4 text-[13px] leading-normal text-slate-600">{footer}</DialogDescription>
                </DialogContent>
            </Dialog>
        </div>
    );
}
