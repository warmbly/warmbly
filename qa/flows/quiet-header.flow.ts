import type { Page } from "@playwright/test";
import { expect, test } from "../lib/proof.ts";

const days = (d: number) => new Date(Date.now() + d * 86400000).toISOString();

// The lite stack runs without billing, so a hosted workspace's plan and balance are stubbed onto it.
async function hosted(page: Page, { status = "active", balance = 42.5 } = {}) {
  await page.route("**/v1/auth/config", async (r) => {
    const response = await r.fetch();
    await r.fulfill({ response, json: { ...await response.json(), billing_enabled: true, self_hosted: false } });
  });
  await page.route("**/v1/auth/instance", (r) => r.fulfill({ json: { self_hosted: false, update_available: false } }));
  await page.route(/\/v1\/subscription$/, (r) =>
    r.fulfill({ json: { id: "s", stripe_customer_id: "c", plan_id: "p", plan: { id: "p", name: "Grow" }, status, current_period_start: days(-10), current_period_end: days(20), cancel_at_period_end: false } }));
  await page.route(/\/v1\/subscription\/balance(\?.*)?$/, (r) =>
    r.fulfill({ json: { unlimited: false, can_add_money: true, balance_usd: balance, monthly_usd: Math.min(balance, 12.5), purchased_usd: Math.max(0, balance - 12.5), monthly_allowance_usd: 20, monthly_used_usd: 7.5, next_reset_at: days(20), top_up: { min_usd: 5, max_usd: 500, presets_usd: [20, 50, 100], default_usd: 50 }, low_balance_usd: 2 } }));
}

// Two teammates online, set straight into the store: the lite stack signs in one person.
async function teammates(page: Page) {
  await page.evaluate(async () => {
    const { useAppStore } = await import(/* @vite-ignore */ "/src/stores/index.ts" as string);
    const noop = () => {};
    const meta = (name: string, action = "viewing") => [{ phx_ref: name, name, page: "/app/campaigns", action }];
    useAppStore.setState({ setConnectionStatus: noop, setConnectionQuality: noop, setPresenceState: noop, clearPresence: noop, connectionStatus: "connected", connectionQuality: "good", presence: { a: meta("Ana Ruiz"), b: meta("Tom Beck", "editing") } });
  });
}

const workspace = (page: Page) => page.getByRole("button", { name: /Dev's Organization/ });

test("the header holds what every page uses, and the workspace menu the rest", async ({ page, proof }) => {
  await hosted(page);
  await page.goto("/app/emails");
  await expect(page.getByRole("row", { name: /dev\.outbound@warmbly\.test/ })).toBeVisible();
  await teammates(page);
  const agent = page.getByRole("button", { name: "Connect an agent" });
  await expect(agent).toBeVisible();
  await expect(page.getByText("Live", { exact: true })).toHaveCount(0);
  await expect(page.getByRole("button", { name: /balance left/ })).toHaveCount(0);
  await proof.chapter("A quieter header", "Teammates, your agent, search, notifications and Remie");
  await proof.dwell();
  await proof.shot("quiet-header", { caption: "The header, with nothing asking for attention" });

  await workspace(page).click();
  await expect(page.getByRole("menuitem", { name: /Plan\s*Grow/ })).toBeVisible();
  await expect(page.getByRole("menuitem", { name: /Balance\s*\$42\.50/ })).toBeVisible();
  await proof.shot("workspace-menu", { caption: "Plan, balance and AI agents live in the workspace menu" });
  await page.getByRole("menuitem", { name: /AI agents/ }).click();
  await expect(page.getByRole("dialog", { name: "AI agents" })).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(page.getByRole("dialog", { name: "AI agents" })).toHaveCount(0);

  await page.getByRole("button", { name: "Search", exact: true }).click();
  await expect(page.getByRole("dialog")).toBeVisible();
  await page.keyboard.press("Escape");

  await page.setViewportSize({ width: 390, height: 844 });
  await proof.dwell(500);
  expect(await page.locator("body").evaluate((b) => b.scrollWidth <= b.clientWidth)).toBe(true);
  await proof.shot("quiet-header-phone", { caption: "The same header on a phone" });
  await workspace(page).click();
  await expect(page.getByRole("menuitem", { name: /AI agents/ })).toHaveCount(0);
  await proof.shot("workspace-menu-phone", { caption: "The workspace menu on a phone" });
});

test("a failed payment, a low balance and a slow connection still show", async ({ page, proof }) => {
  await hosted(page, { status: "past_due", balance: 0.4 });
  await page.goto("/app/emails");
  await expect(page.getByRole("link", { name: "Payment past due" })).toBeVisible();
  await expect(page.getByRole("button", { name: "$0.40 balance left" })).toBeVisible();
  await page.evaluate(async () => {
    const { useAppStore } = await import(/* @vite-ignore */ "/src/stores/index.ts" as string);
    useAppStore.setState({ setConnectionStatus: () => {}, setConnectionQuality: () => {}, connectionStatus: "connected", connectionQuality: "degraded" });
  });
  await expect(page.getByText("Slow connection")).toBeVisible();
  await proof.chapter("When something needs you", "Only then does it come back to the header");
  await proof.dwell();
  await proof.shot("header-alerts", { caption: "A failed payment, a low balance and a slow connection (simulated)" });
});

test("a self-hosted instance shows its version in the menu and an update in the header", async ({ page, proof }) => {
  await page.route("**/v1/auth/instance", (r) =>
    r.fulfill({ json: { self_hosted: true, version: "v1.4.0", update_available: true, latest: { tag: "v1.5.0" } } }));
  await page.goto("/app/emails");
  await expect(page.getByText("Update to v1.5.0")).toBeVisible();
  await workspace(page).click();
  await expect(page.getByText("v1.4.0")).toBeVisible();
  await proof.shot("self-hosted-menu", { caption: "Self-hosted: the running version is a menu row, a waiting update shows in the header" });
});
