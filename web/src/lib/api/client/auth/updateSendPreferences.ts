import Request from "../Request";

export interface SendPreferences {
    undo_send_seconds: number;
    draft_on_empty_reply: boolean;
}

// Both preferences are returned by /auth/me.
export default async function updateSendPreferences(
    data: SendPreferences,
): Promise<SendPreferences> {
    return await Request<SendPreferences>({
        method: "PUT",
        url: "/auth/me/send-preferences",
        data,
        authorization: true,
    });
}
