import { queryOptions, useQuery, useMutation, useQueryClient } from "@tanstack/react-query";
import {
    type BuiltinSkill,
    listSkills,
    createSkill,
    updateSkill,
    deleteSkill,
} from "@/lib/api/client/app/skills/skills";
import type {
    CreateAISkill,
    UpdateAISkill,
} from "@/lib/api/models/app/skills/Skill";

// Org AI skills. Refreshed by the ai_skill spine entry on any mutation.
export const skillsQuery = queryOptions({
    queryKey: ["ai", "skills"],
    queryFn: ({ signal }) => listSkills(signal),
    staleTime: 30_000,
});

export function useSkills(enabled = true) {
    return useQuery({ ...skillsQuery, enabled });
}

export function useToggleSkill() {
    const qc = useQueryClient();
    const key = skillsQuery.queryKey;
    return useMutation({
        mutationFn: async ({ id, name, description, content, enabled }: BuiltinSkill & { id?: string }) => {
            if (id) return updateSkill(id, { enabled });
            return createSkill({ name, description, content, enabled });
        },
        onMutate: async (change) => {
            await qc.cancelQueries({ queryKey: key });
            const previous = qc.getQueryData(key);
            if (previous) qc.setQueryData(key, {
                ...previous,
                data: previous.data.map((s) => s.id === change.id ? { ...s, enabled: change.enabled } : s),
                builtins: previous.builtins?.map((s) => !change.id && s.name === change.name ? { ...s, enabled: change.enabled } : s),
            });
            return previous;
        },
        onError: (_error, _variables, previous) => {
            if (previous) qc.setQueryData(key, previous);
        },
        onSettled: () => qc.invalidateQueries({ queryKey: key }),
    });
}

export function useCreateSkill() {
    const qc = useQueryClient();
    return useMutation({
        mutationFn: (data: CreateAISkill) => createSkill(data),
        onSuccess: () => qc.invalidateQueries({ queryKey: ["ai", "skills"] }),
    });
}

export function useUpdateSkill() {
    const qc = useQueryClient();
    return useMutation({
        mutationFn: (input: { id: string; data: UpdateAISkill }) =>
            updateSkill(input.id, input.data),
        onSuccess: () => qc.invalidateQueries({ queryKey: ["ai", "skills"] }),
    });
}

export function useDeleteSkill() {
    const qc = useQueryClient();
    return useMutation({
        mutationFn: (id: string) => deleteSkill(id),
        onSuccess: () => qc.invalidateQueries({ queryKey: ["ai", "skills"] }),
    });
}
