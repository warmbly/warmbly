import { expect, test } from "../lib/proof.ts";

test.skip(process.env.QA_UNIBOX_CAMPAIGNS_FIXTURES !== "1", "apply fixtures/unibox-campaigns.sql, then set QA_UNIBOX_CAMPAIGNS_FIXTURES=1");

const REVOPS = "RevOps outreach - July";
const AGENCY = "Agency partnerships";

test("read one or several campaigns from the inbox sidebar, or the mail outside them", async ({ page, proof }) => {
  await page.goto("/app/unibox");
  const rows = page.getByRole("button").filter({ has: page.getByLabel("Conversation actions") });
  const list = (text: RegExp) => rows.filter({ hasText: text });
  const include = (name: string) => page.getByRole("checkbox", { name: `Include ${name}` });
  await expect(list(/outbound at Emberly/)).toBeVisible({ timeout: 30_000 });
  await expect(include(REVOPS)).toBeVisible();
  await proof.chapter("Campaigns in the sidebar", "Open one campaign, then tick a second");
  await proof.shot("inbox", { caption: "The inbox, with Campaigns and Outside campaigns in the sidebar" });

  await page.getByRole("button", { name: REVOPS, exact: true }).click();
  await expect(rows).toHaveCount(3);
  await expect(list(/Fieldstone/)).toHaveCount(0);
  await expect(include(REVOPS)).toBeChecked();
  await proof.shot("one-campaign", { caption: "One campaign: only its three conversations" });

  await include(AGENCY).click();
  await expect(rows).toHaveCount(5);
  await expect(list(/Fieldstone/)).toBeVisible();
  await expect(list(/Closing the loop/)).toBeVisible();
  await expect(page.getByText("2 campaigns").first()).toBeVisible();
  await proof.dwell();
  await proof.shot("two-campaigns", { caption: "Two campaigns ticked: both sets of conversations together" });

  await page.reload();
  await expect(rows).toHaveCount(5, { timeout: 30_000 });
  await include(REVOPS).click();
  await expect(rows).toHaveCount(2);

  await proof.chapter("Outside campaigns", "Inbox mail no campaign started");
  await page.getByRole("button", { name: "Outside campaigns", exact: true }).click();
  await expect(list(/Notes from the offsite/)).toBeVisible();
  await expect(list(/Dev seed inbox check/)).toBeVisible();
  await expect(list(/Quick question about outbound/)).toHaveCount(0);
  await expect(list(/Closing the loop/)).toHaveCount(0);
  await proof.dwell();
  await proof.shot("outside-campaigns", { caption: "Outside campaigns: a colleague's email and a direct question, no campaign replies" });

  // Combined with a read state, the two filters narrow together.
  const unread = page.waitForResponse((r) => {
    const { pathname, searchParams: q } = new URL(r.url());
    return pathname === "/v1/unibox/outside-campaigns" && (q.get("read_state") === "unread" || q.get("unseen") === "true");
  });
  await page.getByRole("button", { name: /^Filters/ }).click();
  await page.getByRole("dialog", { name: "Filters" }).getByRole("button", { name: "Unread", exact: true }).click();
  expect((await unread).ok()).toBe(true);
});

test("tick campaigns on a phone without the view picker closing", async ({ page, proof }) => {
  await page.goto("/app/unibox");
  const rows = page.getByRole("button").filter({ has: page.getByLabel("Conversation actions") });
  await expect(rows.first()).toBeVisible({ timeout: 30_000 });
  await proof.chapter("On a phone", "Tick two campaigns in the view picker");
  await page.setViewportSize({ width: 390, height: 844 });
  await page.getByRole("button", { name: "Switch view" }).click();
  const include = (name: string) => page.getByRole("checkbox", { name: `Include ${name}` });
  await include(REVOPS).click();
  await include(AGENCY).click();
  await expect(include(REVOPS)).toBeChecked();
  await expect(include(AGENCY)).toBeChecked();
  await proof.shot("phone-picker", { caption: "The picker stays open while campaigns are ticked" });
  await page.getByRole("button", { name: "Close", exact: true }).click();
  await expect(rows).toHaveCount(5);
  await proof.shot("phone-list", { caption: "Both campaigns' conversations on a phone" });
});
