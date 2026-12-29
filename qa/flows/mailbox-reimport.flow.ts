import { expect, test } from "../lib/proof.ts";

test("Reimporting two existing mailboxes shows two updates and no new connections", async ({ page, proof }) => {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  await page.goto("/app/emails");
  await expect(page.getByRole("row", { name: /dev\.outbound@warmbly\.test/ })).toBeVisible({ timeout: 30_000 });
  await page.getByRole("button", { name: "Add account", exact: true }).first().click();
  const connect = page.getByRole("menuitem", { name: /Connect a mailbox you have/ });
  if (await connect.isVisible()) await connect.click();
  await page.getByRole("button", { name: /Import mailboxes/ }).click();

  // The sign-in host lets both seeded accounts take settings without a live credential check.
  const chooser = page.waitForEvent("filechooser");
  await page.getByRole("button", { name: /Drop a file here/ }).click();
  await (await chooser).setFiles({
    name: "mailboxes.csv",
    mimeType: "text/csv",
    buffer: Buffer.from("Email,Password,SMTP Host\ndev.send@warmbly.test,,smtp.office365.com\ndev.outbound@warmbly.test,,smtp.office365.com\n"),
  });
  const columns = page.getByText("What each column holds", { exact: true });
  const warning = page.getByText("No new mailboxes to add", { exact: true });
  await expect(columns.or(warning)).toBeVisible();
  if (await columns.isVisible()) await page.getByRole("button", { name: "Continue", exact: true }).click();
  await expect(warning).toBeVisible();
  await expect(page.getByText("Will update", { exact: true })).toHaveCount(2);
  const update = page.getByRole("button", { name: "Update 2 mailboxes", exact: true });
  await expect(update).toBeEnabled();
  await proof.shot("review-updates", { caption: "Review identifies both existing addresses before the import starts." });

  await page.getByRole("radio", { name: /^Skip/ }).click();
  await expect(page.getByText("Will skip", { exact: true })).toHaveCount(2);
  await expect(page.getByRole("button", { name: "Nothing to import" })).toBeDisabled();
  await page.getByRole("radio", { name: /^Update password and settings/ }).click();
  await update.click();
  await expect(page.getByText("Import complete", { exact: true })).toBeVisible();
  await page.getByRole("button", { name: "Done", exact: true }).click();
  await page.getByRole("button", { name: /^Imports\b/ }).click();
  const recent = page.getByRole("menuitem", { name: /mailboxes\.csv.*2 updated/ }).first();
  await expect(recent).toBeVisible();
  await proof.shot("recent-updates", { caption: "Recent imports reports two updates for the uploaded CSV." });
  await recent.click();

  const results = page.getByRole("dialog", { name: "Import mailboxes" });
  await results.getByRole("button", { name: /^Connected\s*0$/i, pressed: false }).click();
  await results.getByRole("button", { name: "Show updated mailboxes" }).click();
  await expect(results.getByRole("button", { name: /^Updated\s*2$/i, pressed: true })).toBeVisible();
  await expect(results.getByText("dev.send@warmbly.test", { exact: true })).toBeVisible();
  await expect(results.getByText("dev.outbound@warmbly.test", { exact: true })).toBeVisible();
  await proof.shot("updated-rows", { caption: "The Updated filter shows both mailboxes. Connected stays at zero." });
});
