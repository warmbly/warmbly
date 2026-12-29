// The Accounts page before the first mailbox: one question, how to get one in,
// instead of a dashboard of zeros. Everything else the page's bar offers is a
// link at the bottom.

import type { ReactNode } from "react";
import { Link } from "@tanstack/react-router";
import { BotIcon, ChevronRightIcon, CompassIcon, MailIcon, ShoppingBagIcon } from "lucide-react";
import { Google, Outlook } from "@/components/svg";
import { addMailboxesCopy } from "@/components/app/store/addMailboxesCopy";
import { useShowsOrders } from "@/components/app/store/StoreLinks";
import CloudPoolBanner from "@/components/app/emails/CloudPoolBanner";
import MailboxImportsMenu from "@/components/app/emails/import/MailboxImportsMenu";
import { useClientBrand } from "@/hooks/useClientBrand";
import { useIsMobile } from "@/hooks/use-mobile";
import usePartnerManaged from "@/hooks/usePartnerManaged";
import useWorkspaceWritable from "@/hooks/useWorkspaceWritable";
import type { AddEmailIntent } from "@/lib/addEmailIntent";
import { storeSalesPaused, useStoreState } from "@/lib/api/hooks/app/store/useStore";
import { fmtMonthly } from "@/lib/buy/money";
import { currentPortal } from "@/lib/portal";
import { useAppStore } from "@/stores";

const PROVIDERS = [
    { view: "google", label: "Google", icon: <Google className="size-4" /> },
    { view: "microsoft", label: "Microsoft", icon: <Outlook className="size-4" /> },
    { view: "smtp_imap", label: "Other", icon: <MailIcon className="size-4 text-slate-500" /> },
] as const;

const ROW = "flex w-full items-center gap-3.5 rounded-lg px-2 py-3 text-left transition-colors hover:bg-slate-50 focus-visible:bg-slate-50 outline-none focus-visible:ring-2 focus-visible:ring-sky-200";
const MORE = "text-slate-500 underline-offset-2 hover:text-slate-900 hover:underline";

export default function StartScreen({ selfHosted, onConnect, onInvite }: { selfHosted: boolean; onConnect: (view: AddEmailIntent["view"]) => void; onInvite: () => void }) {
    const firstName = useAppStore((s) => s.user?.first_name);
    const openTour = useAppStore((s) => s.setProductTourOpen);
    const openAgents = useAppStore((s) => s.setAgentMenuOpen);
    const clientBrand = useClientBrand();
    const isMobile = useIsMobile();
    const partner = usePartnerManaged();
    const { writable } = useWorkspaceWritable();
    const store = useStoreState();
    const showsOrders = useShowsOrders();
    const selling = writable && store.kind === "on" && !storeSalesPaused(store.status);
    const price = store.kind === "on" && store.status.metered && store.status.mailbox_monthly_micros > 0 ? store.status.mailbox_monthly_micros : null;

    const body = partner
        ? addMailboxesCopy({ partner, storeOn: selling, writable }).body
        : !writable
          ? "This workspace takes no new mailboxes right now."
          : selfHosted
            ? "Connect the mailbox you send from and start your first campaign."
            : "Connect the mailbox you send from, then start warming it up.";

    return (
        <div className="relative min-h-full px-6 pb-16">
            {/* Hidden until the workspace has an import, which is the one thing already going on here. */}
            <div className="absolute right-4 top-3">
                <MailboxImportsMenu />
            </div>
            <div className="mx-auto max-w-[560px] pt-[max(4rem,13vh)]">
                <h1 className="text-[26px] sm:text-[30px] leading-9 font-medium tracking-[-0.03em] text-slate-900 break-words">
                    {firstName ? `Welcome, ${firstName}` : "Welcome"}
                </h1>
                <p className="mt-2 text-[15px] leading-6 text-slate-500">{body}</p>

                {writable && (
                    <div role="group" aria-label="Connect a mailbox" className="mt-7 grid grid-cols-3 gap-2 sm:gap-2.5">
                        {PROVIDERS.map((p) => (
                            <button
                                key={p.view}
                                type="button"
                                onClick={() => onConnect(p.view)}
                                className="flex h-11 items-center justify-center gap-2 sm:gap-2.5 rounded-lg border border-slate-200 bg-white text-[13.5px] font-medium text-slate-900 transition-colors hover:border-slate-300 hover:bg-slate-50 outline-none focus-visible:ring-2 focus-visible:ring-sky-200"
                            >
                                {p.icon}
                                {p.label}
                            </button>
                        ))}
                    </div>
                )}

                <div className="mt-9 -mx-2 border-t border-slate-100 pt-2">
                    {(selling || (writable && store.kind === "locked")) && (
                        <Link to="/app/emails/buy" className={ROW}>
                            <RowBody
                                icon={<ShoppingBagIcon className="size-4" />}
                                title="Buy new mailboxes"
                                text={selling ? `A domain with mailboxes that set themselves up${price ? `, from ${fmtMonthly(price)}` : ""}` : "Not set up on this instance yet"}
                            />
                        </Link>
                    )}
                    {!clientBrand && !isMobile && (
                        <button type="button" onClick={() => openAgents(true)} className={ROW}>
                            <RowBody icon={<BotIcon className="size-4" />} title="Let your AI agent do it" text="Connect Claude, Codex or Cursor and ask it to set things up" />
                        </button>
                    )}
                    {!currentPortal().portal && (
                        <button type="button" onClick={() => openTour(true)} className={ROW}>
                            <RowBody icon={<CompassIcon className="size-4" />} title="Look around first" text="A tour of the product on sample data" />
                        </button>
                    )}
                </div>

                <div className="mt-5 flex flex-wrap gap-x-5 gap-y-2 text-[12.5px]">
                    {writable && (
                        <>
                            <button type="button" onClick={() => onConnect("bulk")} className={MORE}>Import a list</button>
                            <button type="button" onClick={onInvite} className={MORE}>Invite a client to connect</button>
                        </>
                    )}
                    <Link to="/app/emails/domains" className={MORE}>Sending domains</Link>
                    {showsOrders && <Link to="/app/emails/buy/orders" className={MORE}>Orders</Link>}
                </div>
            </div>
            {selfHosted && <div className="mx-auto mt-12 max-w-[920px]"><CloudPoolBanner /></div>}
        </div>
    );
}

function RowBody({ icon, title, text }: { icon: ReactNode; title: string; text: string }) {
    return (
        <>
            <span className="grid size-9 shrink-0 place-items-center rounded-lg bg-slate-100 text-slate-600">{icon}</span>
            <span className="min-w-0 flex-1">
                <span className="block text-[13.5px] font-medium text-slate-900">{title}</span>
                <span className="block text-[12.5px] text-slate-500">{text}</span>
            </span>
            <ChevronRightIcon className="size-4 shrink-0 text-slate-300" />
        </>
    );
}
