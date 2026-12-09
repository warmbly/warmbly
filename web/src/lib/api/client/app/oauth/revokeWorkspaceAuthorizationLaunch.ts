import Request from "../../Request";

// Withdraws one member's consent for an app to launch campaigns, keeping the app connected.
export default async function revokeWorkspaceAuthorizationLaunch(applicationId: string, userId: string): Promise<{ launch_campaigns: boolean }> {
    return await Request<{ launch_campaigns: boolean }>({
        method: "DELETE",
        url: `/oauth/workspace-authorizations/${applicationId}/members/${userId}/launch`,
        authorization: true,
    });
}
