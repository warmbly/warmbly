import { useQuery } from "@tanstack/react-query";
import { customFieldKeysQuery } from "./useCustomFieldKeys";

// The custom-field filter types the backend evaluates, read from the same response as the keys.
export default function useContactFilterTypes() {
    return useQuery({ ...customFieldKeysQuery, select: (r) => r.filterTypes });
}
