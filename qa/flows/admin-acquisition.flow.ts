import { expect, test } from "../lib/proof.ts";

// Use an isolated admin origin whose seeded account holds view_analytics and an MFA-verified session; see the README.
test.beforeEach(async ({ page }) => {
  test.skip(process.env.QA_ADMIN_ACQUISITION !== "1", "Serve admin/ on localhost against seed data and set QA_ADMIN_ACQUISITION=1.");
  await page.addInitScript(() => {
    const token = localStorage.getItem("auth_token");
    if (token) localStorage.setItem("warmbly_admin_token", token);
  });
});

test("the admin overview leads with customers and where they come from", async ({ page, proof }) => {
  await page.goto("/");
  await expect(page.getByText("Paying customers")).toBeVisible();
  await expect(page.getByText("Where they come from", { exact: true })).toBeVisible();
  await proof.shot("admin-overview-customers", { caption: "Paying customers, signups and their sources lead the overview" });
  await page.getByText("Today by hour").scrollIntoViewIfNeeded();
  await expect(page.getByRole("img", { name: /^Emails sent/ })).toBeVisible();
  await expect(page.getByRole("img", { name: /^Emails today/ })).toBeVisible();
  await proof.shot("admin-overview-sending", { caption: "Campaign and warmup sends per day, and today by hour" });
});

test("the acquisition page compares sources and narrows to one", async ({ page, proof }) => {
  await page.goto("/acquisition");
  await expect(page.getByText("From signup to paying")).toBeVisible();
  await proof.shot("admin-acquisition", { caption: "Signups, new customers and the path between them" });

  const table = page.getByRole("table").first();
  await table.scrollIntoViewIfNeeded();
  await page.getByRole("radiogroup", { name: "Whom to show" }).getByRole("radio", { name: "Paying customers" }).click();
  await expect(page.getByRole("columnheader", { name: "Share of MRR" })).toBeVisible();
  await proof.shot("admin-acquisition-paying", { caption: "The same sources, by what their customers pay" });

  const filtered = page.waitForResponse((r) => r.url().includes("/analytics/acquisition") && r.url().includes("source=google"));
  await table.getByRole("button", { name: /Google/ }).first().click();
  const { signups } = (await (await filtered).json()) as { signups: number };
  await expect(page.locator('[aria-busy="true"]')).toHaveCount(0);
  await expect(page.getByText("Signups, 30d").locator("xpath=following-sibling::*[1]")).toHaveText(signups.toLocaleString("en-US"));
  await expect(page.getByText("Showing only")).toBeVisible();
  await page.getByText("Showing only").scrollIntoViewIfNeeded();
  await proof.shot("admin-acquisition-one-source", { caption: "Every figure on the page narrowed to one source" });
});
