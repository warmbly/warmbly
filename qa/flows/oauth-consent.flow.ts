import { createHash, randomBytes } from "node:crypto";
import { env } from "../lib/env.ts";
import { expect, test } from "../lib/proof.ts";

test("the consent screen groups what an app may do by area", async ({ page, proof }) => {
  const redirect = "http://127.0.0.1:43219/callback";
  const reg = await fetch(`${env.apiURL}/v1/oauth/register`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ client_name: "Claude Code", redirect_uris: [redirect], grant_types: ["authorization_code", "refresh_token"], response_types: ["code"], token_endpoint_auth_method: "none" }),
  });
  expect(reg.status).toBe(201);
  const { client_id } = await reg.json() as { client_id: string };
  const meta = await (await fetch(`${env.apiURL}/.well-known/oauth-protected-resource/v1/mcp`)).json() as { scopes_supported: string[] };
  const challenge = createHash("sha256").update(randomBytes(32).toString("base64url")).digest("base64url");
  const q = new URLSearchParams({ response_type: "code", client_id, redirect_uri: redirect, scope: meta.scopes_supported.join(" "), state: "qa", code_challenge: challenge, code_challenge_method: "S256" });

  await page.goto(`/oauth/authorize?${q}`);
  await expect(page.getByText("It will be able to")).toBeVisible();
  // connect_emails would render as a "Connect" chip under Mailboxes.
  await expect(page.getByText("Connect", { exact: true })).toHaveCount(0);
  const card = page.locator("div.rounded-2xl").filter({ hasText: "It will be able to" }).first();
  await proof.chapter("Consent", "What the app may do, grouped by area");
  await proof.shot("oauth-consent-grouped", { caption: "Scopes grouped by area, launch as its own choice", target: card });
});
