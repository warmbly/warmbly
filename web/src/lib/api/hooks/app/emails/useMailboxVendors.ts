// Vendor accounts and their mailboxes, under their own root so a mailbox
// invalidation does not refetch them; the mailbox_vendor audit spine keeps
// every teammate's view live.
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import {
    createVendorConnection,
    deleteVendorConnection,
    importVendorMailboxes,
    listVendorCatalog,
    listVendorConnections,
    getVendorReconnect,
    listVendorMailboxes,
    reconnectVendorMailboxes,
    completeGraphKitLink,
    setVendorAutoAdd,
    startGraphKitLink,
    updateVendorConnection,
} from "@/lib/api/client/app/emails/imports/mailboxVendors";
import type { MailboxImport } from "@/lib/api/models/app/emails/MailboxImport";
import type {
    CreateVendorRequest,
    ListResponse,
    UpdateVendorRequest,
    VendorConnection,
    VendorImportRequest,
} from "@/lib/api/models/app/emails/MailboxSources";
import { sourceMutationKey } from "./mailboxSourceBusy";
import { SENDING_DOMAINS_KEY } from "./useSendingDomains";
import { MAILBOX_SIGNIN_KEY } from "./useMailboxSignin";

export const VENDORS_KEY = ["mailbox-vendors"] as const;

export function useVendorCatalog(enabled = true) {
    return useQuery({
        queryKey: [...VENDORS_KEY, "catalog"],
        queryFn: listVendorCatalog,
        enabled,
        staleTime: 60 * 60_000,
        retry: false,
    });
}

export function useVendorConnections(enabled = true) {
    return useQuery({
        queryKey: [...VENDORS_KEY, "list"],
        queryFn: listVendorConnections,
        enabled,
        staleTime: 15_000,
        // Mailbox counts move as an import connects rows, which no audit event announces.
        refetchOnMount: "always",
    });
}

// Each read asks the vendor's API, so it is not refetched on focus.
export function useVendorMailboxes(id: string | null) {
    return useQuery({
        queryKey: [...VENDORS_KEY, id, "mailboxes"],
        queryFn: () => listVendorMailboxes(id!),
        enabled: !!id,
        staleTime: 60_000,
        refetchOnWindowFocus: false,
        retry: false,
    });
}

// Writes the account into the list so the caller sees it before the refetch lands.
function useStoreConnection() {
    const qc = useQueryClient();
    return (conn: VendorConnection) => {
        qc.setQueryData<ListResponse<VendorConnection>>([...VENDORS_KEY, "list"], (prev) =>
            prev ? { data: [conn, ...prev.data.filter((c) => c.id !== conn.id)] } : prev,
        );
        qc.invalidateQueries({ queryKey: [...VENDORS_KEY, "list"] });
    };
}

export function useCreateVendorConnection() {
    const store = useStoreConnection();
    const qc = useQueryClient();
    return useMutation({
        mutationKey: sourceMutationKey("vendor-create"),
        mutationFn: (body: CreateVendorRequest) => createVendorConnection(body),
        onSuccess: (conn) => {
            store(conn);
            // A connected account can take over its domains' forwarding and DNS.
            qc.invalidateQueries({ queryKey: SENDING_DOMAINS_KEY });
        },
    });
}

export function useUpdateVendorConnection() {
    const qc = useQueryClient();
    const store = useStoreConnection();
    return useMutation({
        mutationKey: sourceMutationKey("vendor-update"),
        mutationFn: ({ id, body }: { id: string; body: UpdateVendorRequest }) => updateVendorConnection(id, body),
        onSuccess: (conn) => {
            store(conn);
            // A new key can see different mailboxes.
            qc.invalidateQueries({ queryKey: [...VENDORS_KEY, conn.id] });
        },
    });
}

export function useDeleteVendorConnection() {
    const qc = useQueryClient();
    return useMutation({
        mutationKey: sourceMutationKey("vendor-delete"),
        mutationFn: (id: string) => deleteVendorConnection(id),
        onSuccess: () => {
            qc.invalidateQueries({ queryKey: [...VENDORS_KEY, "list"] });
            qc.invalidateQueries({ queryKey: ["graphkit-connection"] });
            qc.invalidateQueries({ queryKey: SENDING_DOMAINS_KEY });
        },
    });
}

export function useImportVendorMailboxes() {
    const qc = useQueryClient();
    return useMutation({
        mutationKey: sourceMutationKey("vendor-import"),
        mutationFn: ({ id, body }: { id: string; body: VendorImportRequest }) => importVendorMailboxes(id, body),
        onSuccess: (job) => {
            qc.setQueryData<MailboxImport>(["emails", "imports", job.id], job);
            qc.invalidateQueries({ queryKey: ["emails", "imports"] });
            qc.invalidateQueries({ queryKey: VENDORS_KEY });
        },
    });
}

export function vendorReconnectKey(id: string) {
    return [...VENDORS_KEY, id, "reconnect"] as const;
}

/** Where the connection's last reconnect stands; the mailbox_vendor audit spine refreshes it as the vendor works. */
export function useVendorReconnect(id: string | null, enabled = true) {
    return useQuery({
        queryKey: vendorReconnectKey(id ?? ""),
        queryFn: () => getVendorReconnect(id!),
        enabled: !!id && enabled,
        staleTime: 15_000,
        retry: false,
    });
}

/** Has the vendor sign in again as the named linked Google mailboxes, or every one. The server decides, so nothing is optimistic. */
export function useStartVendorReconnect() {
    const qc = useQueryClient();
    return useMutation({
        mutationKey: sourceMutationKey("vendor-reconnect"),
        mutationFn: ({ id, emailAccountIds }: { id: string; emailAccountIds?: string[] }) => reconnectVendorMailboxes(id, emailAccountIds),
        onSuccess: (_out, { id }) => {
            // The answer names only the mailboxes asked for; the connection's full progress is read again.
            qc.invalidateQueries({ queryKey: vendorReconnectKey(id) });
            qc.invalidateQueries({ queryKey: MAILBOX_SIGNIN_KEY });
        },
    });
}

/** Sends the browser to GraphKit's consent page; it returns to /app/emails with the session. */
export function useStartGraphKitLink() {
    return useMutation({
        mutationKey: sourceMutationKey("vendor-graphkit-link"),
        mutationFn: startGraphKitLink,
        onSuccess: ({ url }) => {
            window.location.assign(url);
        },
    });
}

export function useCompleteGraphKitLink() {
    const store = useStoreConnection();
    const qc = useQueryClient();
    return useMutation({
        mutationKey: sourceMutationKey("vendor-graphkit-complete"),
        mutationFn: completeGraphKitLink,
        onSuccess: (conn) => {
            store(conn);
            void qc.invalidateQueries({ queryKey: [...VENDORS_KEY, conn.id, "mailboxes"] });
            void qc.invalidateQueries({ queryKey: ["graphkit-connection"] });
        },
    });
}

/** Turning auto-add on or off is predictable, so the list flips first and rolls back on a refusal. */
export function useSetVendorAutoAdd() {
    const qc = useQueryClient();
    const key = [...VENDORS_KEY, "list"];
    return useMutation({
        mutationFn: ({ id, enabled }: { id: string; enabled: boolean }) => setVendorAutoAdd(id, enabled),
        onMutate: async ({ id, enabled }) => {
            await qc.cancelQueries({ queryKey: key });
            const prev = qc.getQueryData<ListResponse<VendorConnection>>(key);
            qc.setQueryData<ListResponse<VendorConnection>>(key, (old) =>
                old ? { data: old.data.map((c) => (c.id === id ? { ...c, auto_add: enabled } : c)) } : old,
            );
            return { prev };
        },
        onError: (_e, _v, ctx) => {
            if (ctx?.prev) qc.setQueryData(key, ctx.prev);
        },
        onSettled: () => qc.invalidateQueries({ queryKey: key }),
    });
}
