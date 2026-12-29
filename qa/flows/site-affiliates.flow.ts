import { expect, test } from "../lib/proof.ts";

test.describe("marketing site affiliates", () => {
  test.skip(process.env.QA_SITE !== "1", "Run against this worktree’s local marketing site with QA_SITE=1.");
  test.use({ signedIn: false });

  test("Estimate monthly and yearly referral commissions", async ({ page, proof }) => {
    await page.goto("/");
    const header = page.getByRole("banner");
    await header.getByRole("link", { name: /Affiliates.*Earn 35%/ }).click();
    await expect(page.getByRole("heading", { level: 1 })).toContainText("Share Warmbly");
    await expect(page.getByRole("link", { name: "Become an affiliate" }).first()).toHaveAttribute("href", "https://partners.warmbly.com/signup");
    await proof.dwell();
    await proof.shot("site-affiliates-hero", { caption: "Affiliate program and commission per monthly workspace subscription" });

    await page.getByRole("link", { name: /Estimate earnings/ }).click();
    const calculator = page.getByRole("region", { name: "Earnings calculator" });
    const result = calculator.getByRole("status");
    await expect(result).toContainText("$1,151.50");
    await expect(result).toContainText("$13,818.00");
    await proof.dwell();
    await proof.shot("site-affiliates-business", { caption: "Ten Business customers paying monthly for a full year" });

    await calculator.getByRole("radio", { name: /Grow/ }).check();
    await calculator.getByRole("slider", { name: "Paying customers" }).fill("5");
    await expect(result).toContainText("$155.75");
    await calculator.getByText("Yearly", { exact: true }).click();
    await expect(result).toContainText("$1,491.00");
    await proof.dwell();
    await proof.shot("site-affiliates-yearly", { caption: "Five Grow customers paying yearly, with commission earned once" });

    const example = page.getByRole("heading", { name: /One customer’s monthly spend/ });
    await example.evaluate((node) => node.parentElement!.scrollIntoView({ block: "center" }));
    await expect(example).toBeVisible();
    await expect(page.getByText("+$31.15", { exact: true }).last()).toBeVisible();
    await proof.dwell();
    await proof.shot("site-affiliates-breakdown", { caption: "Only the workspace base subscription contributes to commission" });
  });
});
