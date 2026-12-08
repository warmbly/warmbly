import { createHash, randomBytes } from "node:crypto";
import { env } from "../lib/env.ts";
import { expect, test } from "../lib/proof.ts";

test("header copies the AI agent setup prompt", async ({ page, context, proof }) => {
  await context.grantPermissions(["clipboard-read", "clipboard-write"]);
  // Report the product tour as finished, so a freshly seeded account never covers the page with it.
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  await page.goto("/app/emails");
  const trigger = page.getByRole("button", { name: "Copy setup prompt for an AI agent" });
  await expect(trigger).toBeVisible();
  await proof.chapter("Connect an agent", "One button in the header copies a prompt for Claude Code, Codex or Cursor");
  await proof.shot("agent-setup-header", { caption: "Copy setup prompt in the header" });

  await trigger.click();
  const menu = page.getByRole("dialog", { name: "AI agents" });
  await expect(menu.getByText("Prompt copied")).toBeVisible();
  await expect(menu.getByText("Waiting for your agent to connect")).toBeVisible();
  expect(await page.evaluate(() => navigator.clipboard.readText())).toContain("/v1/mcp");
  await proof.shot("agent-setup-steps", { caption: "The prompt is copied and the menu waits for the agent" });

  await menu.getByRole("button", { name: "Read the prompt" }).click();
  await expect(menu.getByText("claude mcp add --transport http warmbly", { exact: false })).toBeVisible();
  await proof.shot("agent-setup-prompt", { caption: "The prompt itself" });
});

// Connects the way an MCP agent does: self-registration, PKCE, the consent page, the token exchange.
test("the menu shows the agent once it signs in", async ({ page, context, proof }) => {
  test.setTimeout(90_000);
  await context.grantPermissions(["clipboard-read", "clipboard-write"]);
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  await page.goto("/app/emails");
  await page.getByRole("button", { name: "Copy setup prompt for an AI agent" }).click();
  await expect(page.getByText("Waiting for your agent to connect")).toBeVisible();

  const redirect = "http://127.0.0.1:43219/callback";
  const reg = await fetch(`${env.apiURL}/v1/oauth/register`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ client_name: "Claude Code", redirect_uris: [redirect], grant_types: ["authorization_code", "refresh_token"], response_types: ["code"], token_endpoint_auth_method: "none" }),
  });
  expect(reg.status).toBe(201);
  const { client_id } = await reg.json() as { client_id: string };
  const meta = await (await fetch(`${env.apiURL}/.well-known/oauth-protected-resource/v1/mcp`)).json() as { scopes_supported: string[] };
  const verifier = randomBytes(32).toString("base64url");
  const challenge = createHash("sha256").update(verifier).digest("base64url");

  const consent = await context.newPage();
  let code = "";
  await consent.route(`${redirect}**`, async (route) => {
    code = new URL(route.request().url()).searchParams.get("code") ?? "";
    await route.fulfill({ contentType: "text/html", body: "<p>You can close this tab.</p>" });
  });
  const q = new URLSearchParams({ response_type: "code", client_id, redirect_uri: redirect, scope: meta.scopes_supported.join(" "), state: "qa", code_challenge: challenge, code_challenge_method: "S256" });
  await consent.goto(`/oauth/authorize?${q}`);
  await consent.getByRole("button", { name: "Authorize" }).click();
  // Approving hands out a standing credential, so a session not confirmed recently enters the password.
  const confirm = consent.getByRole("alertdialog");
  await expect.poll(async () => code !== "" || await confirm.isVisible()).toBe(true);
  if (!code) {
    await confirm.locator('input[type="password"]').fill(env.password);
    await confirm.getByRole("button", { name: "Confirm" }).click();
  }
  await expect.poll(() => code).not.toBe("");
  const token = await fetch(`${env.apiURL}/v1/oauth/token`, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "authorization_code", code, redirect_uri: redirect, client_id, code_verifier: verifier }),
  });
  expect(token.status).toBe(200);
  await consent.close();

  await expect(page.getByText("Your agent is connected.")).toBeVisible({ timeout: 15_000 });
  const menu = page.getByRole("dialog", { name: "AI agents" });
  await expect(menu.getByRole("link", { name: /Claude Code/ })).toBeVisible();
  await proof.shot("agent-connected-menu", { caption: "The agent shows up the moment it signs in" });
  await page.keyboard.press("Escape");
  await expect(page.getByRole("button", { name: "AI agents: Claude Code" })).toBeVisible();
  await proof.shot("agent-connected-header", { caption: "The header then shows the connected agent" });
});
