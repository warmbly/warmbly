import { expect, test } from "../lib/proof.ts";

// Requires ../fixtures/campaign-provider-rules.sql applied to this worktree's rich-seed database.
test.skip(process.env.QA_PROVIDER_RULES_FIXTURES !== "1", "Apply qa/fixtures/campaign-provider-rules.sql to this stack's database and set QA_PROVIDER_RULES_FIXTURES=1.");

test("give each email provider its own sending rule and see skipped leads marked", async ({ page, proof }) => {
  const campaign = "/app/campaigns/dddd0d00-0000-0000-0000-000000000001";
  await page.goto(`${campaign}/preferences`);
  const add = page.getByRole("button", { name: "Add a provider rule" });
  await add.scrollIntoViewIfNeeded();
  await expect(add).toBeVisible();
  await proof.chapter("Provider rules", "Skip, route or cap leads by email provider");
  await add.click();
  await expect(page.getByRole("menuitem", { name: "Yahoo Mail" })).toBeVisible();
  await proof.shot("rules-add", { caption: "A rule can cover a whole group or one provider" });
  await page.getByRole("menuitem", { name: "Yahoo Mail" }).click();
  const yahoo = page.getByRole("group", { name: "Rule for Yahoo Mail" });
  await expect(yahoo.getByRole("button", { name: "What to do with Yahoo Mail leads" })).toHaveText("Skip these leads");

  await add.click();
  await page.getByRole("menuitem", { name: "Microsoft", exact: true }).click();
  const microsoft = page.getByRole("group", { name: "Rule for Microsoft" });
  await microsoft.getByRole("button", { name: "What to do with Microsoft leads" }).click();
  await page.getByRole("menuitem", { name: "Only these senders" }).click();
  await expect(microsoft.getByText("Pick at least one provider or mailbox.")).toBeVisible();
  await microsoft.getByRole("button", { name: "Senders for Microsoft" }).click();
  await microsoft.getByRole("checkbox", { name: "Google", exact: true }).click();
  await microsoft.getByRole("checkbox", { name: /@/ }).first().click();
  await expect(microsoft.getByText("All Google mailboxes")).toBeVisible();
  await expect(microsoft.getByRole("checkbox", { checked: true })).toHaveCount(2);
  await proof.shot("rules-senders", { caption: "Pick whole providers, single mailboxes, or both" });
  await page.keyboard.press("Escape");
  await expect(microsoft.getByRole("checkbox")).toHaveCount(0);
  await expect(microsoft.getByRole("button", { name: "Senders for Microsoft" })).toBeFocused();
  await microsoft.getByLabel("Daily limit").fill("25");
  await expect(page.getByText("max 25 / day")).toBeVisible();
  await proof.dwell();
  await proof.shot("rules-set", { caption: "Two rules, with a daily limit" });
  await page.getByText("max 25 / day").evaluate((el) => el.scrollIntoView({ block: "center" }));
  await expect(page.getByText("Yahoo Mail recipients")).toBeVisible();
  await expect(page.getByText("Not emailed by this campaign")).toBeVisible();
  await proof.shot("rules-coverage", { caption: "The coverage panel shows who may write to whom" });

  await page.getByRole("button", { name: "Save changes" }).click();
  await expect(page.getByText("Campaign successfully updated.")).toBeVisible();
  await page.reload();
  await expect(page.getByRole("group", { name: "Rule for Microsoft" }).getByLabel("Daily limit")).toHaveValue("25");

  await page.setViewportSize({ width: 390, height: 844 });
  await page.getByRole("group", { name: "Rule for Microsoft" }).evaluate((el) => el.scrollIntoView({ block: "center" }));
  await expect(page.getByRole("group", { name: "Rule for Microsoft" }).getByRole("button", { name: "What to do with Microsoft leads" })).toHaveText("Only these senders");
  await proof.shot("rules-phone", { caption: "The same rules on a phone" });
  await page.setViewportSize({ width: 1920, height: 1080 });

  await page.goto(`${campaign}/leads`);
  await page.getByRole("button", { name: /^Skipped/ }).first().click();
  const rows = page.locator("tbody tr");
  await expect(rows.filter({ hasText: "Skipped" }).first()).toBeVisible();
  await expect(rows.filter({ hasText: /Queued|Processing|Replied/ })).toHaveCount(0);
  await proof.dwell();
  await proof.shot("rules-leads", { caption: "Skipped leads have their own status and filter" });
});
