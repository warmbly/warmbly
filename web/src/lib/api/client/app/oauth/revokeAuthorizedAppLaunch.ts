import Request from "../../Request";

// Withdraws an app's consent to launch campaigns, keeping it connected.
export default async function revokeAuthorizedAppLaunch(applicationId: string): Promise<{ launch_campaigns: boolean }> {
    return await Request<{ launch_campaigns: boolean }>({
        method: "DELETE",
        url: `/oauth/authorized-apps/${applicationId}/launch`,
        authorization: true,
    });
}
