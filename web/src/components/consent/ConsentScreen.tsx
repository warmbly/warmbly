// The approval screen every access request shares: apps on /oauth/authorize, the CLI and AI agents on /cli.

import type { ComponentProps, ReactNode } from "react";
import { LoaderCircleIcon, ShieldAlertIcon } from "lucide-react";
import ReauthModal from "@/components/app/modals/ReauthModal";
import BrandMark from "@/components/shared/BrandMark";
import { SelectMenu } from "@/components/ui/select-menu";
import { cn } from "@/lib/utils";
import "./identity.css";

const FOCUS = "focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-sky-600";

export function ConsentPage({ children }: { children: ReactNode }) {
    return (
        <main className="flex min-h-dvh w-full items-center justify-center bg-[#f2f5f6] px-3.5 py-5 font-sans tracking-[-0.012em] text-slate-900 sm:p-6 lg:p-8 dark:bg-[#0c1418]">
            {children}
            {/* Approving needs a recent sign-in; the API client opens this prompt and retries. */}
            <ReauthModal />
        </main>
    );
}

export function ConsentCard({ identity, children }: { identity: ReactNode; children: ReactNode }) {
    return (
        <article className="grid w-full min-w-0 max-w-[464px] overflow-clip rounded-[18px] border border-slate-900/10 bg-white shadow-[0_12px_32px_-10px_rgba(32,55,72,0.14),0_2px_6px_-2px_rgba(32,55,72,0.06)] [overflow-wrap:anywhere] min-[42rem]:max-w-[858px] min-[42rem]:grid-cols-[39%_minmax(0,1fr)] dark:border-slate-300 dark:bg-[#1a1e25]">
            {identity}
            <div className="flex min-w-0 flex-col px-5 pt-4 pb-6 sm:px-7 sm:py-7 md:px-9 md:py-[34px]">{children}</div>
        </article>
    );
}

interface IdentityProps {
    mark: ReactNode;
    title: ReactNode;
    eyebrow?: ReactNode;
    /** What sits under the title: a website, or the machine and code asking. */
    meta?: ReactNode;
    picker?: ReactNode;
}

export function ConsentIdentity({ mark, title, eyebrow, meta, picker }: IdentityProps) {
    return (
        <header className="oauth-identity min-w-0 px-5 pt-5 pb-6 sm:px-6 min-[42rem]:pt-7 min-[42rem]:pb-40 md:px-[30px] md:pt-8">
            <BrandMark tone="inherit" className="-ml-1.5 flex w-fit max-w-full items-center gap-1.5 rounded leading-tight focus-visible:outline-2 focus-visible:outline-offset-2 max-sm:[&_span]:text-base" />
            <div className="mt-5 grid grid-cols-[auto_minmax(0,1fr)] items-start gap-x-3 gap-y-1.5 min-[42rem]:mt-[52px] min-[42rem]:block">
                {mark}
                <div className="min-w-0 min-[42rem]:mt-[18px]">
                    {eyebrow && <p className="mb-1.5 text-[13px] font-semibold text-amber-800">{eyebrow}</p>}
                    <h1 className="text-[22px] leading-[1.15] font-semibold tracking-[-0.045em] text-balance min-[42rem]:text-[clamp(24px,3.8vw,32px)]">{title}</h1>
                    {meta}
                </div>
            </div>
            {picker && <div className="mt-5">{picker}</div>}
        </header>
    );
}

/** Who Warmbly cannot vouch for, and what that asks of the person approving. */
export function ConsentWarning({ title = "Not affiliated with Warmbly", children }: { title?: string; children: ReactNode }) {
    return (
        <div className="mb-4 flex gap-2.5 rounded-lg border border-amber-200 bg-amber-50 p-3 text-[13px] leading-normal text-amber-800">
            <ShieldAlertIcon aria-hidden className="mt-0.5 size-4 shrink-0" />
            <div>
                <p className="mb-1 font-semibold text-amber-900">{title}</p>
                <p>{children}</p>
            </div>
        </div>
    );
}

interface WorkspacePickerProps {
    label: string;
    value: string;
    placeholder?: string;
    workspaces: { id: string; name: string }[];
    onChange: (id: string) => void;
    disabled?: boolean;
}

export function WorkspacePicker({ label, value, placeholder = "Choose a workspace", workspaces, onChange, disabled }: WorkspacePickerProps) {
    return (
        <div className="w-full text-left">
            <p className="mb-1.5 text-[12px] font-medium">{label}</p>
            <SelectMenu
                fullWidth
                aria-label={label}
                placeholder={placeholder}
                value={value}
                options={workspaces.map((org) => ({ value: org.id, label: org.name }))}
                onChange={onChange}
                disabled={disabled}
                className={cn("min-h-10 h-auto py-2 text-[13px] [&>span]:whitespace-normal", FOCUS)}
            />
        </div>
    );
}

interface ActionsProps {
    onDeny: () => void;
    onApprove: () => void;
    submitting: boolean;
    disabled?: boolean;
    note: ReactNode;
}

export function ConsentActions({ onDeny, onApprove, submitting, disabled, note }: ActionsProps) {
    return (
        <footer className="mt-auto pt-6">
            <div className="flex gap-2.5 text-sm font-semibold">
                <button
                    type="button"
                    onClick={onDeny}
                    disabled={submitting}
                    className={cn("min-h-11 flex-1 rounded-[9px] border border-slate-300 px-3 py-2 text-slate-800 shadow-xs hover:bg-slate-50 disabled:opacity-60", FOCUS)}
                >
                    Deny
                </button>
                <button
                    type="button"
                    onClick={onApprove}
                    disabled={submitting || disabled}
                    className={cn("min-h-11 flex-[1.3] rounded-[9px] bg-[#123d47] px-3 py-2 text-white shadow-xs enabled:hover:bg-[#0b3038] disabled:cursor-not-allowed disabled:opacity-60 dark:bg-[#afdad5] dark:text-[#10363a] dark:enabled:hover:bg-[#c7e9e5]", FOCUS)}
                >
                    {submitting ? "Authorizing…" : "Authorize"}
                </button>
            </div>
            <p className="mt-3.5 text-center text-[12.5px] text-balance text-slate-500">{note}</p>
        </footer>
    );
}

/** The small card for everything that is not the request itself: checking, refused, finished. */
export function ConsentStatus({ className, ...props }: ComponentProps<"div">) {
    return <div className={cn("w-full min-w-0 max-w-md rounded-2xl border border-slate-200 bg-white p-7 text-center shadow-sm [overflow-wrap:anywhere]", className)} {...props} />;
}

export function ConsentLoading() {
    return (
        <ConsentStatus role="status">
            <LoaderCircleIcon aria-hidden className="mx-auto mb-3 size-5 text-slate-500 motion-safe:animate-spin" />
            <p className="text-sm text-slate-600">Checking the request…</p>
        </ConsentStatus>
    );
}
