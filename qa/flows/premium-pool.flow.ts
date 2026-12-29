import { expect, test } from "../lib/proof.ts";

test.describe("Premium pool pricing", () => {
  test.skip(process.env.QA_PREMIUM_POOL !== "1", "Use the two local billing workspaces described in qa/README.md.");

  test.beforeEach(async ({ page }) => {
    await page.route("**/v1/auth/me", async (route) => {
      const response = await route.fetch();
      await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
    });
    await page.goto("/app/settings/billing");
    const sizes = page.getByRole("group", { name: "Premium pool size" });
    await expect(sizes).toBeVisible();
    await sizes.evaluate((el) => el.scrollIntoView({ block: "center", behavior: "instant" }));
  });

  test.describe("Grow", () => {
    test.use({ account: { email: "owner@warmbly.local", password: "Test1234!" } });

    test("choose 250 slots or Unlimited", async ({ page, proof }) => {
      const sizes = page.getByRole("group", { name: "Premium pool size" });
      await expect(sizes.getByRole("button", { name: /250 slots/ })).toContainText("$149 / month");
      await expect(sizes.getByRole("button", { name: /Unlimited mailboxes/ })).toContainText("$500 / month");
      await expect(sizes).not.toContainText("Business discount");
      await proof.dwell();
      await proof.shot("premium-pool-standard", { caption: "Grow offers 250 slots for $149 or Unlimited for $500 per month." });
    });
  });

  test("review the Business discount before confirming", async ({ page, proof }) => {
    // The local API supplies the plan and rates. Only the Stripe invoice preview is illustrative.
    await page.route("**/v1/subscription/premium-pool/preview?*", (route) => route.fulfill({ json: {
      amount_due_cents: 17500, proration_cents: 17500, currency: "usd",
      next_billing_date: new Date(Date.now() + 15 * 86400000).toISOString(),
    } }));
    const sizes = page.getByRole("group", { name: "Premium pool size" });
    const included = sizes.getByRole("button", { name: /250 slots/ });
    const unlimited = sizes.getByRole("button", { name: /Unlimited mailboxes/ });
    await expect(included).toContainText("Included in your plan");
    await expect(unlimited).toContainText("$500");
    await expect(unlimited).toContainText("$350 / month");
    await expect(unlimited).toContainText("Business discount");
    await unlimited.click();
    await expect(page.getByText("$350 per month with your Business discount")).toBeVisible();
    const change = page.getByRole("button", { name: "Change size" });
    await expect(change).toBeEnabled();
    await proof.dwell();
    await proof.shot("premium-pool-business", { caption: "Business includes 250 slots and saves $150 a month on Unlimited. The proration is an example." });
    await change.click();
    const dialog = page.getByRole("alertdialog", { name: "Change Premium pool size" });
    await expect(dialog).toContainText("$350 per month with your Business discount");
    await proof.dwell();
    await page.keyboard.press("Escape");
    await expect(dialog).toBeHidden();
    await included.click();
    await expect(change).toBeHidden();
  });
});
