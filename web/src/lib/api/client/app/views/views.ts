import type {
    UpdateViewPreferences,
    ViewName,
    ViewPreferencesEnvelope,
} from "@/lib/api/models/app/views/ViewPreferences";
import Request from "../../Request";

// GET /me/views/:view — the caller's saved layout for one list, or the empty
// layout when none is saved. Scoped to the current workspace by the org header.
export async function getViewPreferences<V extends ViewName>(view: V): Promise<ViewPreferencesEnvelope<V>> {
    return await Request<ViewPreferencesEnvelope<V>>({
        method: "GET",
        url: `/me/views/${view}`,
        authorization: true,
    });
}

export async function updateViewPreferences<V extends ViewName>(view: V, body: UpdateViewPreferences<V>): Promise<ViewPreferencesEnvelope<V>> {
    return await Request<ViewPreferencesEnvelope<V>>({
        method: "PUT",
        url: `/me/views/${view}`,
        data: body,
        authorization: true,
    });
}

export async function resetViewPreferences(view: ViewName): Promise<void> {
    await Request<void>({
        method: "DELETE",
        url: `/me/views/${view}`,
        authorization: true,
    });
}
