import { expect, test } from "../lib/proof.ts";

// The plan chooser popup, opened from Settings > Billing. Needs a stack that bills; see the README's billing plans proof.
test("the plan chooser popup", async ({ page, proof }) => {
  test.skip(process.env.QA_BILLING !== "1", "Start the stack with QA_STRIPE_SECRET_KEY so it bills, and set QA_BILLING=1.");
  await page.goto("/app/settings/billing");
  await page.getByRole("button", { name: /Choose a plan|Change plan|Upgrade/ }).first().click();
  const dialog = page.getByRole("dialog");
  const business = process.env.QA_BUSINESS_SOCIAL === "1";
  const benefit = page.getByText("1 free LinkedIn or other social account", { exact: true });
  const showMobilePlan = async (target: typeof benefit) => {
    await page.setViewportSize({ width: 390, height: 844 });
    await target.evaluate((el) => el.scrollIntoView({ block: "center", behavior: "instant" }));
    await expect(target).toBeInViewport();
    await proof.dwell(500);
  };
  await expect(dialog).toBeVisible();
  await proof.dwell(900);
  await proof.shot("plans-popup", { caption: "The plan chooser popup" });
  if (business) {
    await showMobilePlan(dialog.locator(benefit));
    await proof.shot("plans-popup-mobile", { caption: "The Business plan in the mobile plan chooser" });
    await page.setViewportSize({ width: 1920, height: 1080 });
  }

  await page.keyboard.press("Escape");
  await expect(dialog).toBeHidden();
  await page.goto("/app/settings/billing/plans");
  await expect(page.getByText("Compare plans")).toBeVisible();
  await proof.dwell(900);
  await proof.shot("billing-plans-tab", { caption: "Settings > Billing > Plans: the same plan cards" });

  if (business) {
    await expect(benefit).toBeVisible();
    await page.setViewportSize({ width: 1920, height: 1740 });
    await expect(page.getByText("Promo code", { exact: true })).toBeInViewport();
    await proof.dwell(400);
    await proof.shot("billing-plans-full", { caption: "Every plan, including Business and its free social account" });
    await showMobilePlan(benefit);
    await proof.shot("billing-plans-mobile", { caption: "Business on the mobile web dashboard" });
  }
});
