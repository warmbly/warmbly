// Edit form of the key drawer: everything PATCH /api-keys/:id accepts that the create dialog also offers.

import React from "react";
import { CheckIcon, Loader2Icon } from "lucide-react";
import toast from "react-hot-toast/headless";

import { MultilineInput, TextInput } from "@/components/ui/field";
import type { UpdateAPIKeyInput } from "@/lib/api/client/app/api-keys/updateAPIKey";
import useAPIPermissions from "@/lib/api/hooks/app/api-keys/useAPIPermissions";
import useUpdateAPIKey from "@/lib/api/hooks/app/api-keys/useUpdateAPIKey";
import buildError from "@/lib/helper/buildError";
import type { AppError } from "@/lib/api/client/normalizeError";
import type APIKey from "@/lib/api/models/app/apikeys/APIKey";
import { hasBits, toggleBits } from "@/lib/bitmask";
import { Field, IPListInput, PermissionMatrix, RateLimitSetter, parseIPs } from "./KeyFields";

export default function EditKeyForm({
    apiKey,
    onDone,
    onCancel,
    onDirtyChange,
}: {
    apiKey: APIKey;
    onDone: () => void;
    onCancel: () => void;
    onDirtyChange: (dirty: boolean) => void;
}) {
    const perms = useAPIPermissions();
    const update = useUpdateAPIKey();

    const [name, setName] = React.useState(apiKey.name);
    const [description, setDescription] = React.useState(apiKey.description ?? "");
    const [permissions, setPermissions] = React.useState(apiKey.permissions);
    const [rateLimit, setRateLimit] = React.useState(apiKey.rate_limit_per_minute);
    const [ips, setIPs] = React.useState((apiKey.allowed_ips ?? []).join("\n"));

    const available = React.useMemo(
        () => perms.data?.permissions.filter((p) => hasBits(perms.data.grantable, p.value)) ?? [],
        [perms.data],
    );
    // The API refuses a permission set its editor could not hold, so a stronger key keeps the one it has.
    const beyondRole = !!perms.data && !hasBits(perms.data.grantable, apiKey.permissions);

    // Only what changed is sent, so an edit never overwrites a field somebody else just changed.
    const changes = React.useMemo(() => {
        const out: UpdateAPIKeyInput = {};
        if (name.trim() !== apiKey.name) out.name = name.trim();
        if (description.trim() !== (apiKey.description ?? "")) out.description = description.trim();
        if (permissions !== apiKey.permissions) out.permissions = permissions;
        if (rateLimit !== apiKey.rate_limit_per_minute) out.rate_limit_per_minute = rateLimit;
        const list = parseIPs(ips);
        if (list.join() !== (apiKey.allowed_ips ?? []).join()) out.allowed_ips = list;
        return out;
    }, [apiKey, name, description, permissions, rateLimit, ips]);
    const dirty = Object.keys(changes).length > 0;
    React.useEffect(() => onDirtyChange(dirty), [dirty, onDirtyChange]);

    const problem = !name.trim() ? "Give the key a name." : permissions === 0 ? "Pick at least one permission." : null;

    async function save() {
        if (problem || update.isPending) return;
        if (!dirty) return onDone();
        try {
            await update.mutateAsync({ id: apiKey.id, data: changes });
            toast.success("Key updated");
            onDone();
        } catch (err) {
            toast.error(buildError(err as AppError));
        }
    }

    return (
        <>
            <div className="flex-1 overflow-y-auto px-5 py-4 space-y-4">
                <Field label="Name">
                    <TextInput value={name} onChange={setName} autoFocus maxLength={255} className="w-full" />
                </Field>
                <Field label="Description" optional>
                    <MultilineInput value={description} onChange={setDescription} placeholder="Where is this key used?" className="w-full" />
                </Field>
                <Field label="Permissions" hint={beyondRole ? undefined : "Changes apply from the key's next request. Its secret stays the same."}>
                    {perms.isPending ? (
                        <div className="h-24 rounded-md bg-slate-50 animate-pulse" />
                    ) : perms.isError ? (
                        <div className="rounded-md border border-rose-200 bg-rose-50 px-3 py-3 text-[11.5px] text-rose-700 flex items-center justify-between gap-2">
                            <span>Couldn't load permissions.</span>
                            <button type="button" onClick={() => perms.refetch()} className="font-medium underline underline-offset-2 hover:no-underline">
                                Retry
                            </button>
                        </div>
                    ) : beyondRole ? (
                        <p className="rounded-md border border-slate-200 bg-slate-50 px-3 py-3 text-[11.5px] text-slate-600 leading-relaxed">
                            This key can do more than your role in this workspace allows, so its permissions can only be changed by someone
                            whose role includes all of them.
                        </p>
                    ) : (
                        <PermissionMatrix
                            permissions={available}
                            bitmask={permissions}
                            onToggle={(value) => setPermissions((m) => toggleBits(m, value))}
                            className="max-h-80"
                        />
                    )}
                </Field>
                <Field label="Rate limit" hint="Requests over the limit get a 429 with Retry-After.">
                    <RateLimitSetter value={rateLimit} onChange={setRateLimit} />
                </Field>
                <Field label="Allowed IPs" optional hint="Comma- or newline-separated. Supports CIDR (10.0.0.0/8). Empty = any.">
                    <IPListInput value={ips} onChange={setIPs} />
                </Field>
            </div>
            <div className="h-12 px-4 border-t border-slate-200 flex items-center gap-2 bg-white shrink-0">
                <span className="flex-1 min-w-0 truncate text-[11.5px] text-rose-600">{problem}</span>
                <button
                    type="button"
                    onClick={onCancel}
                    className="h-7 px-3 rounded-md border border-slate-200 text-[12px] text-slate-700 hover:border-slate-300"
                >
                    Cancel
                </button>
                <button
                    type="button"
                    onClick={save}
                    disabled={!!problem || !dirty || update.isPending}
                    className="h-7 px-3 rounded-md bg-sky-600 hover:bg-sky-700 text-white text-[12px] font-medium inline-flex items-center gap-1.5 disabled:opacity-60"
                >
                    {update.isPending ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <CheckIcon className="w-3 h-3" />}
                    Save changes
                </button>
            </div>
        </>
    );
}
