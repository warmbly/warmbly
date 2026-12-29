// Standalone layout for the OAuth consent screen. It requires a logged-in user
// (the human granting access) but deliberately renders WITHOUT the dashboard
// chrome — a third-party app sent the browser here, so it should look like a
// focused approval page, not the app. The route's beforeLoad sends a signed-out
// visitor to login.

import { Outlet } from "@tanstack/react-router";

import { ConsentPage } from "@/components/consent/ConsentScreen";

export default function OAuthLayout() {
    return <ConsentPage><Outlet /></ConsentPage>;
}
