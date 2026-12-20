import { createHash, randomBytes } from "node:crypto";
import { env } from "../lib/env.ts";
import { expect, test } from "../lib/proof.ts";

test.beforeEach(async ({ page, context }) => {
  await context.grantPermissions(["clipboard-read", "clipboard-write"]);
  // Report the product tour as finished, so a freshly seeded account never covers the page with it.
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  if (process.env.QA_VIEWER_WORKSPACE) {
    await page.goto("/select-org");
    await page.getByRole("button", { name: /Dev's Organization/ }).click();
    await expect(page).toHaveURL(/\/app\//);
  }
});

test("header copies the AI agent setup prompt", async ({ page, proof }) => {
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
  await menu.getByRole("button", { name: "Hide the prompt" }).click();
  await menu.getByRole("button", { name: "Copy URL" }).click();
  await expect(menu.getByText("Server URL copied")).toBeVisible();
  expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(`${env.apiURL}/v1/mcp`);
  await proof.shot("agent-setup-url", { caption: "Copy the server URL for GraphKit or an MCP client" });
});

// Connects the way an MCP agent does: self-registration, PKCE, the consent page, the token exchange.
test("the menu shows the agent once it signs in", async ({ page, context, proof }) => {
  test.setTimeout(90_000);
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
  const { refresh_token } = await token.json() as { refresh_token: string };
  try {
    await consent.close();
    await expect(page.getByText("Your agent is connected.")).toBeVisible({ timeout: 15_000 });
    const menu = page.getByRole("dialog", { name: "AI agents" });
    await expect(menu.getByRole("link", { name: /Claude Code/ })).toBeVisible();
    await proof.shot("agent-connected-menu", { caption: "The agent shows up the moment it signs in" });
    await menu.getByRole("button", { name: "Copy URL" }).click();
    await expect(menu.getByText("Add the URL to your app.")).toBeVisible();
    expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(`${env.apiURL}/v1/mcp`);
    await page.keyboard.press("Escape");
    await expect(page.getByRole("button", { name: "AI agents: Claude Code" })).toBeVisible();
    await proof.shot("agent-connected-header", { caption: "The header then shows the connected agent" });
    await page.getByRole("button", { name: "AI agents: Claude Code" }).click();
    await menu.getByRole("link", { name: /Claude Code/ }).click();
    const apps = page.getByRole("list", { name: "Authorized apps" });
    await expect(apps.getByText("Claude Code")).toBeInViewport();
    await expect(apps.getByRole("button", { name: "Stop launching" })).toHaveCount(0);
    await proof.shot("agent-authorizations", { caption: "Manage your own connections in Settings → Security" });
    await page.setViewportSize({ width: 390, height: 844 });
    const security = page.locator("#authorized-apps");
    await security.scrollIntoViewIfNeeded();
    await security.getByRole("button", { name: "Copy URL" }).click();
    expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(`${env.apiURL}/v1/mcp`);
    await apps.getByRole("button", { name: "Revoke" }).click();
    const dialog = page.getByRole("alertdialog");
    await expect(dialog.getByText(/every connection to "Claude Code"/)).toBeVisible();
    await dialog.getByRole("button", { name: "Cancel" }).click();
    await expect(dialog).toBeHidden();
    await apps.getByRole("button", { name: "Revoke" }).click();
    await dialog.getByRole("button", { name: "Revoke access" }).click();
    await expect(apps.getByText("Claude Code")).toHaveCount(0);
    await expect(security.getByText("No authorized apps in this workspace.")).toBeVisible();
    await proof.shot("agent-revoked", { caption: "Revocation removes the agent from this workspace" });
  } finally {
    const revoked = await fetch(`${env.apiURL}/v1/oauth/revoke`, {
      method: "POST",
      body: new URLSearchParams({ client_id, token: refresh_token, token_type_hint: "refresh_token" }),
    });
    expect(revoked.ok).toBe(true);
  }
});

test("copy the Warmbly server URL and review GraphKit access", async ({ page, proof }) => {
  test.setTimeout(120_000);
  await page.goto("/app/settings/oauth-apps");
  await expect(page.getByRole("button", { name: "Copy URL" })).toBeVisible();
  await proof.chapter("Connect GraphKit", "Copy your server URL and choose what GraphKit can access");
  await page.setViewportSize({ width: 390, height: 844 });
  await page.getByRole("button", { name: "Copy URL" }).click();
  await expect(page.getByRole("button", { name: "Copied", exact: true })).toBeVisible();
  expect(await page.evaluate(() => navigator.clipboard.readText())).toBe(`${env.apiURL}/v1/mcp`);
  await proof.shot("oauth-server-url", { caption: "Copy this instance’s URL from Settings on a phone" });

  const params = new URLSearchParams({
    client_id: "wmcid_graphkit",
    redirect_uri: "https://api.graphkit.com/email-oauth/warmbly/callback",
    response_type: "code",
    scope: "read_campaigns write_campaigns read_contacts write_contacts bulk_contacts webhooks",
    state: "qa",
    code_challenge: randomBytes(32).toString("base64url"),
    code_challenge_method: "S256",
  });
  // Stop before leaving the local instance.
  await page.goto(`/oauth/authorize?${params}`);
  await expect(page.getByRole("heading", { name: "GraphKit" })).toBeVisible();
  await expect(page.getByText("api.graphkit.com", { exact: true })).toBeVisible();
  await expect(page.getByText(/Receive replies, bounces and unsubscribes/)).toBeVisible();
  await expect(page.getByText("Launch and pause campaigns")).toHaveCount(0);
  const approve = page.getByRole("button", { name: "Authorize", exact: true });
  await expect(approve).toBeEnabled();
  await approve.scrollIntoViewIfNeeded();
  await expect(approve).toBeInViewport();
  expect(await page.locator("body").evaluate((body) => body.scrollWidth <= body.clientWidth)).toBe(true);
  await proof.shot("graphkit-consent-phone", { caption: "GraphKit permissions and the approval controls on a phone" });
  await page.setViewportSize({ width: 1920, height: 1080 });
  await expect(approve).toBeInViewport();
  await proof.shot("graphkit-consent", { caption: "Review the workspace, access and return address before authorizing" });
  await page.getByRole("button", { name: "6 permissions" }).click();
  const permissions = page.getByRole("dialog", { name: "All 6 permissions" });
  await expect(permissions.getByText("bulk_contacts", { exact: true })).toBeVisible();
  await expect(permissions.getByText("webhooks", { exact: true })).toBeVisible();
  await proof.shot("graphkit-permissions", { caption: "See the individual permissions behind each group" });
  await permissions.getByRole("button", { name: "Close" }).click();
  await expect(permissions).toBeHidden();
  if (process.env.QA_VIEWER_WORKSPACE) {
    const workspace = page.getByRole("button", { name: "Warmbly workspace" });
    await expect(workspace).toBeVisible();
    const owner = await workspace.innerText();
    await workspace.click();
    await page.getByRole("menuitem", { name: process.env.QA_VIEWER_WORKSPACE, exact: true }).click();
    await expect(page.getByRole("alert").filter({ hasText: "needs all the listed permissions" })).toBeVisible();
    await expect(approve).toBeDisabled();
    await proof.shot("graphkit-viewer", { caption: "A read-only role cannot approve GraphKit access" });
    await workspace.click();
    await page.getByRole("menuitem", { name: owner.trim(), exact: true }).click();
    await expect(workspace).toHaveText(owner.trim());
    await expect(approve).toBeEnabled();
  }

  params.set("client_id", "wmcid_graphkit_mailboxes");
  params.set("scope", "read_emails write_emails");
  await page.goto(`/oauth/authorize?${params}`);
  await expect(page.getByRole("heading", { name: "GraphKit Mailboxes" })).toBeVisible();
  await expect(page.getByText(/Warmup sends email/)).toBeVisible();
  await expect(approve).toBeEnabled();
  await proof.shot("graphkit-mailboxes", { caption: "Approve mailbox controls separately from campaign access" });
  await page.getByRole("button", { name: "2 permissions" }).click();
  const mailboxAccess = page.getByRole("dialog", { name: "All 2 permissions" });
  await expect(mailboxAccess.getByText("read_emails", { exact: true })).toBeVisible();
  await expect(mailboxAccess.getByText("write_emails", { exact: true })).toBeVisible();
  await mailboxAccess.getByRole("button", { name: "Close" }).click();

  params.set("client_id", "wmcid_graphkit_workspace");
  params.set("scope", "read_emails write_emails read_campaigns write_campaigns read_contacts write_contacts read_unibox write_unibox read_analytics bulk_contacts bulk_campaigns webhooks send_campaigns read_templates write_templates read_crm write_crm read_audit_logs integrations warmup_routing ai_agent ai_research manage_reports import_tools read_store manage_store read_social manage_social read_team");
  await page.goto(`/oauth/authorize?${params}`);
  await expect(page.getByRole("heading", { name: "GraphKit Workspace" })).toBeVisible();
  await expect(page.getByText("Connect both workspaces", { exact: true })).toBeVisible();
  await expect(page.getByText("Social accounts and conversations", { exact: true })).toBeVisible();
  const sending = page.getByRole("checkbox", { name: /Send email and launch campaigns/ });
  await expect(sending).toBeChecked();
  await proof.chapter("Connect both workspaces", "Keep sending optional while connecting agents, social accounts and mailboxes");
  await proof.shot("graphkit-workspace", { caption: "Review agent access, costs and the connected workspace" });
  await page.setViewportSize({ width: 390, height: 844 });
  await sending.uncheck();
  await expect(approve).toBeEnabled();
  await approve.scrollIntoViewIfNeeded();
  await expect(approve).toBeInViewport();
  expect(await page.locator("body").evaluate((body) => body.scrollWidth <= body.clientWidth)).toBe(true);
  await proof.shot("graphkit-workspace-send-off", { caption: "Connect with email sending and campaign launch switched off" });
  params.set("warmbly_organization_id", "00000000-0000-0000-0000-000000000001");
  await page.goto(`/oauth/authorize?${params}`);
  await expect(page.getByRole("alert").filter({ hasText: /workspace where you started/ })).toBeVisible();
  await expect(approve).toBeDisabled();

  await page.setViewportSize({ width: 1440, height: 900 });
  await page.goto("/app/integrations/all");
  await page.getByText("GraphKit", { exact: true }).first().click();
  await expect(page).toHaveURL(/\/app\/integrations\/graphkit$/);
  const card = page.getByRole("region", { name: "GraphKit connection" });
  await expect(card).toBeVisible();
  await expect(card.getByText(/Two-way access needs public HTTPS/)).toBeVisible();
  await proof.shot("graphkit-self-host", { caption: "A private installation explains how to enable two-way access" });
  await page.getByRole("link", { name: "Social accounts", exact: true }).last().click();
  await expect(page).toHaveURL(/\/app\/settings\/social$/);
  await expect(page.getByRole("button", { name: "Link social accounts", exact: true })).toBeEnabled();
  await card.scrollIntoViewIfNeeded();
  await proof.shot("graphkit-social-only", { caption: "Connect social accounts separately from agent and mailbox access" });

  // Simulate a private social link whose connecting member lost access.
  let restored = false;
  let paired = false;
  let checkFailed = false;
  await page.route("**/v1/graphkit/connection", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: {
      ...await response.json(), social: false, social_only: restored && !paired, social_paused: !restored,
      can_link_social: paired, can_link_social_only: false,
      ...(paired ? { workspace_id: "00000000-0000-0000-0000-000000000002", workspace_name: "Example Partner", reason: "other_member" }
        : { social_workspace_name: "Example Social" }),
    } });
  });
  await page.route("**/v1/social/status", async (route) => {
    if (checkFailed) {
      await route.fulfill({ status: 503, json: { code: "service_unavailable", message: "Try again." } });
      return;
    }
    const response = await route.fetch();
    await route.fulfill({ response, json: {
      ...await response.json(), available: restored, mode: restored ? "linked" : "none",
      linked_workspace: restored ? { name: "Example Social" } : null, accounts: 0,
    } });
  });
  await page.goto("/app/integrations/connected");
  const savedLink = page.getByRole("link").filter({ hasText: "Social access is paused." });
  await savedLink.getByRole("button", { name: "Manage" }).click();
  await expect(page).toHaveURL(/\/app\/integrations\/graphkit$/);
  await expect(card).toContainText("Social access to Example Social is paused.");
  await page.getByRole("link", { name: "Social accounts", exact: true }).last().click();
  await expect(page).toHaveURL(/\/app\/settings\/social$/);
  await page.setViewportSize({ width: 390, height: 844 });
  await expect(page.getByText("Social accounts are unavailable", { exact: true })).toBeVisible();
  await expect(card).toContainText("Social access to Example Social is paused.");
  await expect(page.getByRole("button", { name: "Link social accounts", exact: true })).toHaveCount(0);
  const retry = page.getByRole("button", { name: "Check access again" });
  const unlink = card.getByRole("button", { name: "Unlink social accounts" });
  await expect(unlink).toBeEnabled();
  await Promise.all([
    page.waitForResponse("**/v1/graphkit/connection"),
    page.waitForResponse("**/v1/social/status"),
    retry.click(),
  ]);
  await expect(page.getByText("Social accounts are still unavailable", { exact: true })).toBeVisible();
  await unlink.scrollIntoViewIfNeeded();
  expect(await page.locator("body").evaluate((body) => body.scrollWidth <= body.clientWidth)).toBe(true);
  await proof.shot("graphkit-social-recovery", { caption: "Retry or unlink a paused social connection on a private server (simulated access change)" });
  await unlink.click();
  const confirmUnlink = page.getByRole("alertdialog", { name: "Unlink social accounts" });
  await expect(confirmUnlink).toContainText("Unlink Example Social?");
  await confirmUnlink.getByRole("button", { name: "Cancel" }).click();
  await expect(confirmUnlink).toBeHidden();
  await expect(unlink).toBeEnabled();
  checkFailed = true;
  await retry.click();
  await expect(page.getByText("Couldn’t check access. Try again.", { exact: true })).toBeVisible({ timeout: 15_000 });
  await expect(retry).toBeEnabled();
  await proof.shot("graphkit-social-retry", { caption: "A failed refresh leaves the saved connection and retry available (simulated outage)" });
  checkFailed = false;
  restored = true;
  await retry.click();
  await expect(retry).toBeHidden();
  await expect(page.getByText("Linked to Example Social", { exact: true })).toBeVisible();
  await expect(page.getByRole("button", { name: "Unlink social accounts" })).toBeEnabled();
  paired = true;
  restored = false;
  await page.reload();
  await expect(card).toContainText("Access to Example Partner is paused");
  await expect(retry).toBeEnabled();
  await retry.click();
  await expect(page.getByText("Social accounts are still unavailable", { exact: true })).toBeVisible();
  await expect(unlink).toHaveCount(0);
  await proof.shot("graphkit-paired-recovery", { caption: "Check a saved two-way connection after the connecting member loses access (simulated role change)" });
});
