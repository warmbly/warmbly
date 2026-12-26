import { ExternalLinkIcon, ShieldQuestionIcon } from "lucide-react";
import { useConfirm } from "@/hooks/context/confirm";
import { useAccessRestricted, useWriteGuard } from "@/hooks/usePermission";
import { useResolveVerification } from "@/lib/api/hooks/app/unibox/verifications";
import type { UniboxEmailDetail } from "@/lib/api/models/app/unibox/UniboxEmail";

function verificationDestination(raw?: string): URL | null {
    if (!raw || raw.length > 2048 || !/^https?:\/\//i.test(raw) || /[\s\\<>"\p{Cc}\p{Cf}]/u.test(raw)) return null;
    let url: URL;
    try {
        url = new URL(raw);
    } catch {
        return null;
    }
    const labels = url.hostname.split(".");
    const suffix = labels.at(-1) ?? "";
    if (url.username || url.password || url.port === "0" || labels.length < 2 ||
        !/^(?:[a-z]{2,63}|xn--[a-z0-9-]+)$/.test(suffix) ||
        ["localhost", "local", "internal", "lan", "home", "arpa", "invalid", "onion"].includes(suffix) ||
        labels.some((label) => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) return null;
    return url;
}

interface Props {
    id: string;
    notice: NonNullable<UniboxEmailDetail["sender_verification"]>;
}

export function VerificationNotice({ id, notice }: Props) {
    const destination = verificationDestination(notice.url);
    const resolve = useResolveVerification(id);
    const confirm = useConfirm();
    const write = useWriteGuard("MANAGE_CAMPAIGNS");
    const restricted = useAccessRestricted();
    const canResolve = notice.pending && !restricted && write.allowed;

    function markResolved() {
        confirm.show(
            "Confirm only after completing the verification or identifying a false alarm. Follow-ups can resume once all requests and holds clear.",
            async () => { await resolve.mutateAsync(); },
            undefined,
            { title: "Mark this request as resolved?", confirmLabel: "Mark resolved", tone: "primary" },
        );
    }

    return (
        <div className="sm:ml-10 mb-3 rounded-md border border-amber-200 bg-amber-50/70 px-3 py-2 text-[12px] text-amber-900">
            <div className="flex items-center gap-2 font-medium">
                <ShieldQuestionIcon className="size-4 shrink-0" />
                Sender verification requested
            </div>
            <p className="mt-1">{destination
                ? "Check the destination before opening this external link. Only proceed if you recognize it."
                : "No verification link was identified. Review the original message before taking action."}</p>
            <div className="mt-2 flex flex-wrap items-center gap-2">
                {destination && (
                    <a href={destination.href} target="_blank" rel="noopener noreferrer"
                        onClick={canResolve ? markResolved : undefined}
                        className="inline-flex min-w-0 items-center gap-1 rounded-md border border-amber-300 bg-white px-2 py-1 hover:underline">
                        <span className="break-all">Verify manually on {destination.origin}</span>
                        <ExternalLinkIcon className="size-3 shrink-0" />
                    </a>
                )}
                {canResolve && (
                    <button type="button" onClick={markResolved} disabled={resolve.isPending}
                        className="rounded-md px-2 py-1 font-medium text-sky-800 hover:underline">
                        Mark resolved
                    </button>
                )}
            </div>
        </div>
    );
}
