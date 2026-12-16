import type { Page } from "@playwright/test";
import { expect, test } from "../lib/proof.ts";

// These synthetic rows wait for Microsoft sign-in, so the walkthrough never connects to a provider.
async function reviewList(page: Page, name: string) {
  await page.getByPlaceholder(/alex@acme.com,password/).fill(
    `Email,Password,SMTP Host\n${name}@example.test,,smtp.office365.com`,
  );
  const next = page.getByRole("button", { name: "Continue", exact: true });
  await next.click();
  const settings = page.getByRole("button", { name: /Settings for every mailbox/ });
  await page.getByPlaceholder(/alex@acme.com,password/).waitFor({ state: "hidden" });
  await next.or(settings).first().waitFor();
  if (!await settings.isVisible()) await next.click();
  await expect(settings).toBeVisible();
  return settings;
}

test("Warmup settings carry over to the next mailbox import", async ({ page, proof }) => {
  await page.goto("/app/emails");
  await page.getByRole("button", { name: "Add account", exact: true }).first().click();
  const connect = page.getByRole("menuitem", { name: /Connect a mailbox you have/ });
  if (await connect.isVisible()) await connect.click();
  await page.getByRole("button", { name: /Import mailboxes/ }).click();
  const settings = await reviewList(page, "alex");
  await settings.click();
  const fields = page.getByRole("spinbutton");
  await fields.nth(2).fill("5");
  await fields.nth(3).fill("30");
  await fields.nth(4).fill("2");
  await fields.nth(5).fill("45");
  const remember = page.getByRole("checkbox", { name: /Remember these warmup settings/ });
  await expect(remember).toBeChecked();
  await proof.dwell();
  await proof.shot("batch-warmup", { caption: "Editing the ramp selects On and offers to remember the settings for this workspace." });
  await page.getByRole("button", { name: "Import 1 mailbox", exact: true }).click();
  await page.getByRole("button", { name: "Import another list" }).click();
  const second = await reviewList(page, "sam");
  await expect(second).toContainText("Saved preference");
  await proof.dwell();
  await proof.shot("saved-warmup", { caption: "The next batch shows the saved values before import." });
  await second.click();
  await fields.nth(5).fill("35");
  await remember.uncheck();
  await expect(remember).not.toBeChecked();
  await proof.dwell();
  await proof.shot("one-time-warmup", { caption: "A different reply rate can apply to this batch alone." });
});
