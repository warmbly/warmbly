import type { OAuthAuthorizedApp } from "@/lib/api/models/app/oauth/OAuthApp";

/** The member's AI agents, last used first. MCP agents register themselves; an integration someone authorized is not one. An older backend sends no flag. */
export function connectedAgents(apps: OAuthAuthorizedApp[] = []): OAuthAuthorizedApp[] {
    return apps
        .filter((a) => a.self_registered !== false)
        .sort((a, b) => String(b.last_used_at ?? "").localeCompare(String(a.last_used_at ?? "")));
}
