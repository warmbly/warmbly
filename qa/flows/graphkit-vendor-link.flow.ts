import type { Page } from "@playwright/test";

import { env } from "../lib/env.ts";
import { expect, test } from "../lib/proof.ts";

// Runs against the GraphKit simulator (`GRAPHKIT_API_URL=fake`, the `make backend` default), whose linked workspace is "Acme Outreach".

test.beforeEach(async ({ page }) => {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
});

async function openVendorImport(page: Page) {
  await page.getByRole("button", { name: /^Add account/ }).first().click();
  const connect = page.getByRole("menuitem", { name: /Connect a mailbox you have/ });
  if (await connect.isVisible().catch(() => false)) await connect.click();
  await page.getByRole("button", { name: /Inbox vendor/ }).click();
}

test("link a GraphKit workspace and import its mailboxes with no API key", async ({ page, proof }) => {
  test.setTimeout(180_000);
  await page.goto("/app/emails");
  await openVendorImport(page);

  const link = page.getByRole("button", { name: /^Link GraphKit/ });
  await expect(link).toBeVisible({ timeout: 20_000 });
  await proof.chapter("Link GraphKit", "GraphKit sits above the key vendors and takes no API key");
  await proof.dwell(600);
  await proof.shot("graphkit-vendor-picker", { caption: "The vendor picker: GraphKit is linked, the others take an API key" });

  // The simulator's stand-in consent page is addressed on BACKEND_PUBLIC_URL's default, not this stack: approve it there.
  await page.route("**/v1/emails/vendors/graphkit/sandbox/link/**", (route) => route.abort());
  let session = "";
  await page.route("**/v1/emails/vendors/graphkit/link", async (route) => {
    const response = await route.fetch();
    const body = (await response.json()) as { url: string };
    session = body.url.split("/").pop() ?? "";
    await route.fulfill({ response, json: body });
  });
  await link.click();
  await expect.poll(() => session, { timeout: 20_000 }).not.toBe("");
  const res = await page.request.post(`${env.apiURL}/v1/emails/vendors/graphkit/sandbox/link/${session}`, {
    form: { decision: "allow" },
    maxRedirects: 0,
  });
  await page.goto(res.headers()["location"] ?? "");

  // GraphKit returns to Mailboxes, and the wizard opens on the linked workspace's mailboxes.
  await expect(page.getByText("ada@acmeoutreach.co").first()).toBeVisible({ timeout: 30_000 });
  await expect(page.getByText("Authorizing").first()).toBeVisible();
  await proof.chapter("Pick mailboxes", "Back from GraphKit, straight to the workspace's mailboxes");
  await proof.dwell(900);
  await proof.shot("graphkit-pick-mailboxes", { caption: "Ready, Authorizing and Admin rows; the admin mailbox is left out of select-all" });

  await page.getByRole("button", { name: /Select every mailbox not connected yet/ }).click();
  await proof.dwell(600);
  await proof.shot("graphkit-picked", { caption: "Select-all picks every mailbox but the admin one" });
  await page.getByRole("button", { name: /^Continue/ }).click();
  await page.getByRole("button", { name: /^Import \d+ mailbox/ }).click();
  await expect(page.getByRole("button", { name: "Done" })).toBeVisible({ timeout: 60_000 });
  await proof.dwell(4000);
  await proof.shot("graphkit-import-run", { caption: "The import runs in the background; Authorizing rows wait and connect on their own" });
  await page.getByRole("button", { name: "Done" }).click();

  // The configured state: the linked account in the vendor list.
  await openVendorImport(page);
  await expect(page.getByText("Auto-adds new mailboxes")).toBeVisible({ timeout: 20_000 });
  await proof.chapter("Linked", "The workspace stays linked and adds new mailboxes on its own");
  await proof.dwell(600);
  await proof.shot("graphkit-linked-account", { caption: "Your vendor accounts: Acme Outreach, linked, auto-adding new mailboxes" });
  await page.getByRole("button", { name: /^More for / }).first().click();
  await expect(page.getByRole("menuitem", { name: /Stop adding new mailboxes/ })).toBeVisible();
  await proof.shot("graphkit-linked-menu", { caption: "The account's menu: auto-add, link again, unlink" });
  await page.keyboard.press("Escape");
  await page.keyboard.press("Escape");

  // A mailbox it brought in names the workspace and carries the auto-add switch.
  const row = page.getByRole("row", { name: /ada@acmeoutreach\.co/ }).first();
  await expect(async () => {
    await page.goto("/app/emails");
    await expect(row).toBeVisible({ timeout: 5_000 });
  }).toPass({ timeout: 90_000 });
  await row.click();
  const source = page.getByText(/GraphKit · Acme Outreach/);
  await expect(source).toBeVisible({ timeout: 20_000 });
  await source.scrollIntoViewIfNeeded();
  await proof.dwell(900);
  // The simulator's tokens open no real Gmail, so the drawer's own health reads an error; the shot is the connection rows.
  await proof.shot("graphkit-mailbox-drawer", {
    caption: "The mailbox drawer: imported from GraphKit's Acme Outreach, with the workspace's auto-add switch",
    target: page.getByText("Imported from").locator("xpath=../.."),
  });
});
