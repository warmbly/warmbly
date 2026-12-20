import { useState, type Dispatch, type SetStateAction } from "react";
import { useIsMutating, useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import toast from "react-hot-toast/headless";
import { getViewPreferences, updateViewPreferences } from "@/lib/api/client/app/views/views";
import useFeatureStatus from "@/lib/api/hooks/app/subscription/useFeatureStatus";
import type { MailboxImportSettings } from "@/lib/api/models/app/emails/MailboxImport";
import type { MailboxImportPreferences, UpdateViewPreferences } from "@/lib/api/models/app/views/ViewPreferences";
import { useAppStore, useCurrentOrg, useUser } from "@/stores/useAppStore";

export const warmupNumbers = ["warmup_start", "warmup_max", "warmup_increase", "warmup_reply_rate"] as const;
const importKeys = ["warmup", ...warmupNumbers] as const;

type Draft = { owner: string; settings?: MailboxImportSettings; remember?: boolean };
export type ImportBatch = ReturnType<typeof useImportSettings>;

function warmupOnly(settings: MailboxImportSettings): MailboxImportPreferences {
    return Object.fromEntries(importKeys.filter((key) => settings[key] !== undefined).map((key) => [key, settings[key]]));
}

function warmupIssue(settings: MailboxImportSettings) {
    if (warmupNumbers.some((key) => settings[key] !== undefined && !Number.isInteger(settings[key]))) {
        return "Use whole numbers for warmup settings.";
    }
    if (settings.warmup_start !== undefined && settings.warmup_max !== undefined && settings.warmup_start > settings.warmup_max) {
        return "The starting warmup volume cannot exceed the maximum.";
    }
    return null;
}

function useWarmupPreference<V extends "mailbox_import" | "mailbox_warmup_days">(view: V, enabled: boolean, refetchOnWindowFocus: boolean) {
    const userId = useUser()?.id;
    const orgId = useCurrentOrg()?.id;
    const queryClient = useQueryClient();
    const queryKey = ["views", userId, orgId, view];
    const preferences = useQuery({
        queryKey,
        queryFn: async () => (await getViewPreferences(view)).preferences,
        enabled: !!userId && !!orgId && enabled,
        retry: false,
        refetchOnWindowFocus,
        refetchOnReconnect: false,
    });

    const saving = useIsMutating({ mutationKey: queryKey }) > 0;
    const save = useMutation({
        mutationKey: queryKey,
        scope: { id: `${view}:${userId}:${orgId}` },
        mutationFn: async (layout: UpdateViewPreferences<V>["layout"]) => {
            const state = useAppStore.getState();
            if (!userId || !orgId || state.user?.id !== userId || state.currentOrganization?.id !== orgId) return;
            const result = await updateViewPreferences(view, { layout });
            await queryClient.cancelQueries({ queryKey });
            queryClient.setQueryData(queryKey, result.preferences);
        },
        onError: () => {
            toast.error("Warmbly couldn't save your warmup preferences for next time.");
        },
    });

    return {
        layout: preferences.data?.layout,
        loading: enabled && (saving || (refetchOnWindowFocus ? preferences.isFetching : preferences.isLoading)),
        failed: enabled && preferences.isError,
        ready: !!preferences.data && !preferences.isError,
        save: save.mutate,
    };
}

export default function useImportSettings({ mode = "import", updateExisting = false }: {
    mode?: "import" | "single" | "inactive";
    updateExisting?: boolean;
} = {}) {
    const userId = useUser()?.id;
    const orgId = useCurrentOrg()?.id;
    const features = useFeatureStatus();
    const canWarmup = mode !== "inactive" && features.data?.can_use_warmup !== false;
    const importing = mode === "import";
    const ramp = useWarmupPreference("mailbox_import", canWarmup && importing, importing);
    const days = useWarmupPreference("mailbox_warmup_days", canWarmup, importing);
    const owner = `${userId}:${orgId}:${mode}`;
    const [draft, setDraft] = useState<Draft>({ owner });
    if (draft.owner !== owner) setDraft({ owner });
    const saved: MailboxImportSettings = canWarmup ? { ...(importing ? ramp.layout : {}), ...days.layout } : {};
    const edited = draft.owner === owner ? draft.settings : undefined;
    const settings: MailboxImportSettings = { ...(edited ?? saved) };
    if (!canWarmup) delete settings.warmup;
    // Keep hidden values in the draft in case the user switches back to On.
    if (!canWarmup || settings.warmup === false) {
        for (const key of warmupNumbers) delete settings[key];
        delete settings.warmup_days;
        delete settings.update_existing_warmup_days;
    }
    if (!updateExisting) delete settings.update_existing_warmup_days;
    const rampChanged = importing && importKeys.some((key) => saved[key] !== settings[key]);
    const daysChanged = settings.warmup !== false && saved.warmup_days !== settings.warmup_days;
    const changed = rampChanged || daysChanged;
    const rememberNext = draft.remember ?? true;
    const hasSaved = Object.keys(saved).length > 0;

    const setSettings: Dispatch<SetStateAction<MailboxImportSettings>> = (next) => {
        setDraft((prev) => prev.owner !== owner ? prev : {
            ...prev,
            settings: typeof next === "function" ? next(prev.settings ?? saved) : next,
        });
    };

    function resetWarmup() {
        const next = { ...settings };
        for (const key of importKeys) delete next[key];
        delete next.warmup_days;
        delete next.update_existing_warmup_days;
        setSettings(changed ? { ...next, ...saved } : next);
    }

    // Remember only the batch choices the server accepted, never a file's rows or a cancelled draft.
    function remember() {
        const state = useAppStore.getState();
        if (state.user?.id !== userId || state.currentOrganization?.id !== orgId) return;
        if (!canWarmup || !rememberNext || !days.ready || (importing && !ramp.ready)) return;
        if (rampChanged) ramp.save(warmupOnly(settings));
        if (daysChanged) days.save({ warmup_days: settings.warmup_days });
    }

    return {
        settings,
        setSettings,
        canWarmup,
        updateExisting,
        issue: warmupIssue(settings),
        hasSaved,
        changed,
        resetWarmup,
        rememberNext,
        setRememberNext: (remember: boolean) => setDraft((prev) => ({ ...prev, remember })),
        edited: !!edited,
        loading: features.isLoading || (!edited && (ramp.loading || days.loading)),
        loadFailed: ramp.failed || days.failed,
        remember,
        startOver: () => setDraft({ owner }),
    };
}
