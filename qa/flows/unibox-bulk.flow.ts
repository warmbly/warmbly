import { expect, test } from "../lib/proof.ts";

const enabled = process.env.QA_UNIBOX_BULK_FIXTURES === "1";
test.skip(!enabled, "apply fixtures/unibox-bulk.sql, then set QA_UNIBOX_BULK_FIXTURES=1");

// The local database answers in milliseconds; a hosted one does not, and the wait is what this shows.
test.beforeEach(async ({ page }) => {
  await page.route("**/v1/unibox/folder", async (route) => {
    if (route.request().method() === "PATCH") await new Promise((done) => setTimeout(done, 700));
    await route.continue();
  });
});

test("archive the loaded conversations in All mail and they stay put", async ({ page, proof }) => {
  await page.goto("/app/unibox/all");
  const rows = page.getByRole("button").filter({ has: page.getByLabel("Conversation actions") });
  await expect(rows.nth(8)).toBeVisible({ timeout: 30_000 });
  await proof.chapter("All mail", "Select the loaded conversations and archive them");
  await page.getByRole("button", { name: "Select", exact: true }).click();
  await page.getByRole("checkbox", { name: "Select all loaded" }).click();
  const bar = page.getByRole("toolbar", { name: "Selection actions" });
  await expect(bar).toBeVisible();
  await proof.dwell(900);
  await proof.shot("all-mail-selected", { caption: "All loaded conversations are ticked" });
  const filed = page.waitForResponse((r) => r.request().method() === "PATCH" && r.url().endsWith("/unibox/folder"));
  await bar.getByRole("button", { name: "Archive" }).click();
  await filed;
  await proof.dwell(2500);
  await expect(rows.nth(8)).toBeVisible();
  await proof.shot("all-mail-archived", { caption: "All mail keeps archived conversations, so no row leaves" });
});

test("archive the loaded conversations in Inbox in one step", async ({ page, proof }) => {
  // How many conversations each selection was offered, as the server answered it.
  const offered: number[] = [];
  page.on("response", async (r) => {
    if (r.request().method() === "GET" && r.url().includes("/unibox/thread-ids")) offered.push(((await r.json()) as { data: string[] }).data.length);
  });
  await page.goto("/app/unibox/inbox");
  const rows = page.getByRole("button").filter({ has: page.getByLabel("Conversation actions") });
  await expect(rows.nth(8)).toBeVisible({ timeout: 30_000 });
  await proof.chapter("Inbox", "Archive the loaded conversations");
  await page.getByRole("button", { name: "Select", exact: true }).click();
  await page.getByRole("checkbox", { name: "Select all loaded" }).click();
  const bar = page.getByRole("toolbar", { name: "Selection actions" });
  await expect(bar).toBeVisible();
  await proof.dwell(900);
  const filed = page.waitForResponse((r) => r.request().method() === "PATCH" && r.url().endsWith("/unibox/folder"));
  await bar.getByRole("button", { name: "Archive" }).click();
  await expect(rows.nth(8)).toBeVisible();
  await filed;
  await proof.dwell(2500);
  await expect(rows.nth(8)).toBeVisible();
  await proof.shot("inbox-archived", { caption: "The next conversations take their place" });
  await page.getByRole("button", { name: "Select", exact: true }).click();
  await page.getByRole("checkbox", { name: "Select all loaded" }).click();
  await expect.poll(() => offered.length).toBe(2);
  expect(offered[0] - offered[1], "the archived conversations are not offered again").toBe(50);
  await expect(page.getByRole("button", { name: `Select all ${offered[1].toLocaleString("en-US")} in Inbox` })).toBeEnabled();
});

test("take the whole Inbox on a phone", async ({ page, proof }) => {
  await page.goto("/app/unibox/inbox");
  const rows = page.getByRole("button").filter({ has: page.getByLabel("Conversation actions") });
  await expect(rows.nth(3)).toBeVisible({ timeout: 30_000 });
  await page.setViewportSize({ width: 360, height: 740 });
  await page.getByRole("button", { name: "Select", exact: true }).click();
  await page.getByRole("checkbox", { name: "Select all loaded" }).click();
  await page.getByRole("button", { name: /^Select all 1,\d{3} in Inbox$/ }).click();
  await expect(page.getByRole("button", { name: "Clear selection", exact: true })).toBeInViewport({ ratio: 0.99 });
  const archive = page.getByRole("toolbar", { name: "Selection actions" }).getByRole("button", { name: "Archive" });
  await expect(archive).toBeInViewport({ ratio: 0.99 });
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth), "the page fits").toBe(true);
  await proof.dwell(600);
  await proof.shot("phone-everything-selected", { caption: "The strip and the actions fit a 360 px phone" });
});

test("select every conversation in Inbox and archive them together", async ({ page, proof }) => {
  await page.goto("/app/unibox/inbox");
  const rows = page.getByRole("button").filter({ has: page.getByLabel("Conversation actions") });
  await expect(rows.nth(8)).toBeVisible({ timeout: 30_000 });
  await proof.chapter("Inbox", "Take the whole view, not only the loaded rows");
  await page.getByRole("button", { name: "Select", exact: true }).click();
  await page.getByRole("checkbox", { name: "Select all loaded" }).click();
  const rest = page.getByRole("button", { name: /^Select all 1,\d{3} in Inbox$/ });
  await expect(rest).toBeVisible();
  await proof.dwell();
  await proof.shot("select-all-offer", { caption: "The strip says how many are ticked and offers the rest" });
  await rest.click();
  await expect(page.getByText(/^All 1,\d{3} conversations in Inbox are selected\.$/)).toBeVisible();
  await proof.dwell();
  await proof.shot("everything-selected", { caption: "The whole Inbox is selected" });

  const bar = page.getByRole("toolbar", { name: "Selection actions" });
  await bar.getByRole("button", { name: "Delete" }).click();
  const confirm = page.getByRole("alertdialog");
  await expect(confirm.getByText(/not loaded in the list/)).toBeVisible();
  await proof.dwell();
  await proof.shot("delete-confirm", { caption: "Deleting a whole view asks first" });
  await confirm.getByRole("button", { name: "Cancel" }).click();
  await expect(confirm).toBeHidden();

  await bar.getByRole("button", { name: "Archive" }).click();
  await expect(page.getByText(/Archiving 1,\d{3} conversations/)).toBeVisible();
  await proof.shot("archiving", { caption: "Progress while the batches go through" });
  await expect(page.getByText(/^Archived 1,\d{3}/)).toBeVisible({ timeout: 60_000 });
  await expect(page.getByText("All caught up")).toBeVisible();
  await proof.dwell(1500);
  await proof.shot("inbox-empty", { caption: "Every conversation was filed, with Undo on the message" });
});
