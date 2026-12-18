import { queryOptions, useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import {
    approveControlPlaneDraft,
    bulkApproveControlPlaneDrafts,
    getControlPlaneCoverage,
    getControlPlaneDraft,
    getControlPlaneMetrics,
    getControlPlaneSettings,
    listControlPlaneDrafts,
    publishControlPlaneArtifact,
    listControlPlanePolicies,
    overrideControlPlaneRisk,
    rejectControlPlaneDraft,
    requestControlPlaneRevision,
    revokeControlPlaneRisk,
    updateControlPlaneDraft,
    updateControlPlaneSettings,
} from "@/lib/api/client/app/controlplane";
import type { ControlPlaneDraftFilter } from "@/lib/api/models/app/controlplane/ControlPlane";

export const controlPlaneDraftsQuery = (filter: ControlPlaneDraftFilter) =>
    queryOptions({
        queryKey: ["controlplane", "drafts", filter],
        queryFn: () => listControlPlaneDrafts(filter),
        staleTime: 15_000,
    });

export function useControlPlaneDrafts(filter: ControlPlaneDraftFilter, enabled = true) {
    return useQuery({ ...controlPlaneDraftsQuery(filter), enabled });
}

export const controlPlaneDraftQuery = (id: string | undefined) =>
    queryOptions({
        queryKey: ["controlplane", "draft", id],
        queryFn: () => getControlPlaneDraft(id as string),
        enabled: !!id,
    });

export function useControlPlaneDraft(id: string | undefined) {
    return useQuery(controlPlaneDraftQuery(id));
}

export const controlPlaneSettingsQuery = (campaignId: string | undefined) =>
    queryOptions({
        queryKey: ["controlplane", "settings", campaignId],
        queryFn: () => getControlPlaneSettings(campaignId as string),
        enabled: !!campaignId,
    });

export function useControlPlaneSettings(campaignId: string | undefined) {
    return useQuery(controlPlaneSettingsQuery(campaignId));
}

export function useControlPlaneCoverage(campaignId: string | undefined, stepIndex = 1) {
    return useQuery({
        queryKey: ["controlplane", "coverage", campaignId, stepIndex],
        queryFn: () => getControlPlaneCoverage(campaignId as string, stepIndex),
        enabled: !!campaignId,
    });
}

function invalidate(queryClient: ReturnType<typeof useQueryClient>) {
    return Promise.all([
        queryClient.invalidateQueries({ queryKey: ["controlplane"] }),
        queryClient.invalidateQueries({ queryKey: ["campaigns"] }),
    ]);
}

export function useUpdateControlPlaneSettings() {
    const queryClient = useQueryClient();
    return useMutation({
        mutationFn: ({ campaignId, data }: { campaignId: string; data: Parameters<typeof updateControlPlaneSettings>[1] }) =>
            updateControlPlaneSettings(campaignId, data),
        onSuccess: () => invalidate(queryClient),
    });
}

export function useUpdateControlPlaneDraft() {
    const queryClient = useQueryClient();
    return useMutation({
        mutationFn: ({ id, data }: { id: string; data: Parameters<typeof updateControlPlaneDraft>[1] }) =>
            updateControlPlaneDraft(id, data),
        onSuccess: () => invalidate(queryClient),
    });
}

export function useApproveControlPlaneDraft() {
    const queryClient = useQueryClient();
    return useMutation({
        mutationFn: ({ id, expectedRevisionId, acknowledgeWarnings }: { id: string; expectedRevisionId: string; acknowledgeWarnings: boolean }) =>
            approveControlPlaneDraft(id, expectedRevisionId, acknowledgeWarnings),
        onSuccess: () => invalidate(queryClient),
    });
}

export function useRejectControlPlaneDraft() {
    const queryClient = useQueryClient();
    return useMutation({
        mutationFn: ({ id, expectedRevisionId, reason }: { id: string; expectedRevisionId: string; reason: string }) =>
            rejectControlPlaneDraft(id, expectedRevisionId, reason),
        onSuccess: () => invalidate(queryClient),
    });
}

export function useRequestControlPlaneRevision() {
    const queryClient = useQueryClient();
    return useMutation({
        mutationFn: ({ id, expectedRevisionId, reason }: { id: string; expectedRevisionId: string; reason: string }) =>
            requestControlPlaneRevision(id, expectedRevisionId, reason),
        onSuccess: () => invalidate(queryClient),
    });
}

export function useOverrideControlPlaneRisk() {
    const queryClient = useQueryClient();
    return useMutation({
        mutationFn: ({ id, reason, hours }: { id: string; reason: string; hours?: number }) =>
            overrideControlPlaneRisk(id, { reason, expires_in_hours: hours }),
        onSuccess: () => invalidate(queryClient),
    });
}

export function useRevokeControlPlaneRisk() {
    const queryClient = useQueryClient();
    return useMutation({
        mutationFn: (id: string) => revokeControlPlaneRisk(id),
        onSuccess: () => invalidate(queryClient),
    });
}

export function useBulkApproveControlPlaneDrafts() {
    const queryClient = useQueryClient();
    return useMutation({
        mutationFn: (items: { draft_id: string; revision_id: string }[]) => bulkApproveControlPlaneDrafts(items),
        onSuccess: () => invalidate(queryClient),
    });
}

export function useControlPlanePolicies(enabled = true) {
    return useQuery({
        queryKey: ["controlplane", "policies"],
        queryFn: () => listControlPlanePolicies(),
        enabled,
    });
}

export function usePublishControlPlaneArtifact() {
    const queryClient = useQueryClient();
    return useMutation({
        mutationFn: (data: { html: string; expires_in_hours?: number; campaign_id?: string }) => publishControlPlaneArtifact(data),
        onSuccess: () => invalidate(queryClient),
    });
}

export function useControlPlaneMetrics(campaignId: string | undefined, windowDays = 30) {
    return useQuery({
        queryKey: ["controlplane", "metrics", campaignId, windowDays],
        queryFn: () => getControlPlaneMetrics(campaignId as string, windowDays),
        enabled: !!campaignId,
    });
}
