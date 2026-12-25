import { isPersonalDomain } from "@/lib/companyLogo";
import { WORKSPACE_NAME_MAX, nameError } from "@/lib/displayName";

/** Whether a name is the one a new account's workspace is created with (displayname.DefaultWorkspace). */
export function isDefaultWorkspaceName(name: string): boolean {
    return name === "My Organization" || name.endsWith("'s Organization");
}

/** A workspace name read off a company address ("mia@north-star.io" gives "North Star"), or "" for a personal one. */
export function workspaceNameFromEmail(email: string | null | undefined): string {
    const domain = (email ?? "").split("@")[1]?.toLowerCase() ?? "";
    if (!domain.includes(".") || isPersonalDomain(domain)) return "";
    const labels = domain.split(".");
    // Skips the "co" of "acme.co.uk".
    const at = labels.length > 2 && labels[labels.length - 2].length <= 3 ? labels.length - 3 : labels.length - 2;
    const name = labels[at]
        .split("-")
        .filter(Boolean)
        .map((w) => w[0].toUpperCase() + w.slice(1))
        .join(" ")
        .slice(0, WORKSPACE_NAME_MAX);
    return nameError("Workspace name", name, "workspace") ? "" : name;
}
