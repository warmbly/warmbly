import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";

import type { CLIAuthAccess } from "@/lib/api/models/app/cliauth/CLIAuth";
import { approveCLIAuthCode, denyCLIAuthCode, describeCLIAuthCode } from "@/lib/api/client/app/cliauth/cliAuth";

export const CLI_AUTH_KEY = ["cli-auth"];

export function useCLIAuthCode(code: string) {
    return useQuery({
        queryKey: [...CLI_AUTH_KEY, "code", code],
        queryFn: () => describeCLIAuthCode(code),
        enabled: code.length === 9,
        retry: false,
        staleTime: 0,
    });
}

// What approving into organizationId would grant, capped to the member's role there.
export function useCLIAuthGrant(code: string, organizationId: string, enabled: boolean) {
    return useQuery({
        queryKey: [...CLI_AUTH_KEY, "grant", code, organizationId],
        queryFn: () => describeCLIAuthCode(code, organizationId),
        enabled: enabled && code.length === 9 && !!organizationId,
        retry: false,
        staleTime: 0,
    });
}

export function useApproveCLIAuthCode() {
    const qc = useQueryClient();
    return useMutation({
        mutationFn: ({ code, organizationId, access }: { code: string; organizationId: string; access: CLIAuthAccess }) =>
            approveCLIAuthCode(code, organizationId, access),
        // The approval mints a key, so the API keys list is stale everywhere.
        onSuccess: () => void qc.invalidateQueries({ queryKey: ["api-keys"] }),
    });
}

export function useDenyCLIAuthCode() {
    return useMutation({ mutationFn: (code: string) => denyCLIAuthCode(code) });
}
