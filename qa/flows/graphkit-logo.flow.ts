import type { Page } from "@playwright/test";

import { expect, test } from "../lib/proof.ts";

// The OS stays dark throughout: the mark has to follow the dashboard's own theme.
test.use({ colorScheme: "dark" });

test.beforeEach(async ({ page }) => {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
});

async function openVendorPicker(page: Page) {
  await page.goto("/app/emails");
  await expect(page.getByRole("row", { name: /dev\.outbound@warmbly\.test/ })).toBeVisible({ timeout: 45_000 });
  await page.getByRole("button", { name: "Add account", exact: true }).first().click();
  const connect = page.getByRole("menuitem", { name: /Connect a mailbox you have/ });
  if (await connect.isVisible().catch(() => false)) await connect.click();
  await page.getByRole("button", { name: /Inbox vendor/ }).click({ timeout: 30_000 });
  await expect(page.getByRole("button", { name: /^Link GraphKit/ })).toBeVisible({ timeout: 20_000 });
}

test("the GraphKit logo follows the dashboard theme on a dark-mode computer", async ({ page, proof }) => {
  test.setTimeout(180_000);
  await openVendorPicker(page);
  await proof.chapter("Light dashboard, dark OS", "The GraphKit logo is black on its white tile");
  await proof.dwell(900);
  await proof.shot("graphkit-logo-light", { caption: "Dark OS, light dashboard: the GraphKit logo is visible" });

  await page.evaluate(() => localStorage.setItem("theme", "dark"));
  await openVendorPicker(page);
  await expect(page.locator("html")).toContainClass("dark");
  await proof.chapter("Dark dashboard", "The logo turns light with the dashboard's own theme");
  await proof.dwell(900);
  await proof.shot("graphkit-logo-dark", { caption: "Dark dashboard: the logo turns light" });
});
