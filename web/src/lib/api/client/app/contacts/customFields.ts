import Request from "../../Request";
import type { SearchContactsFilterType } from "@/lib/api/models/app/contacts/search-contacts.types";

export interface CustomFieldKeys {
    keys: string[];
    // The custom-field filter types the backend evaluates; absent from a release that predates the list.
    filterTypes?: SearchContactsFilterType[];
}

// GET /contacts/custom-fields: the org's distinct contact custom-field keys,
// frequency-ranked, so a personalization picker can suggest real fields instead
// of making the user type them blind.
export default async function getCustomFieldKeys(): Promise<CustomFieldKeys> {
    const body = await Request<{ data: string[]; filter_types?: SearchContactsFilterType[] }>({
        method: "GET",
        url: "/contacts/custom-fields",
        authorization: true,
    });
    return { keys: body?.data ?? [], filterTypes: body?.filter_types };
}
