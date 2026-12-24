import { useMutation, useQueryClient } from "@tanstack/react-query";
import type Organization from "@/lib/api/models/app/organizations/Organization";
import updateOrganization from "@/lib/api/client/app/organizations/updateOrganization";
import { useAppStore } from "@/stores";
import { organizationsQuery } from "./useOrganizations";

export default function useUpdateOrganization() {
    const queryClient = useQueryClient();

    return useMutation({
        mutationFn: (data: Partial<Organization>) => updateOrganization(data),
        onSuccess: (org, data) => {
            // The switcher and the workspace pickers read the list, which is not refetched on mount.
            if (data.name !== undefined) {
                queryClient.setQueryData(organizationsQuery.queryKey, (list) => list?.map((o) => (o.id === org.id ? { ...o, name: org.name } : o)));
                const { organizations, setOrganizations } = useAppStore.getState();
                // An empty list is one not loaded yet; setting it would drop the selected workspace.
                if (organizations.length > 0) setOrganizations(organizations.map((o) => (o.id === org.id ? { ...o, name: org.name } : o)));
            }
            // The list is confirmed in the background; nothing waits on it.
            void queryClient.invalidateQueries({ queryKey: organizationsQuery.queryKey });
            return queryClient.invalidateQueries({ queryKey: ["organizations", "current"] });
        },
    });
}
