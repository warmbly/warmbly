import { expect, test } from "../lib/proof.ts";

test.use({
  signedIn: false,
  reducedMotion: "reduce",
  // The full mobile pages exceed the GPU's 16,384 pixel texture limit.
  launchOptions: { args: ["--disable-gpu", "--disable-gpu-compositing"] },
});

test.describe("Business social accounts", () => {
  test.skip(process.env.QA_SITE !== "1", "Run against the local marketing site with QA_SITE=1.");

  test("Compare the Business allowance on the landing and pricing pages", async ({ page, proof }) => {
    for (const [name, path] of [["landing", "/"], ["pricing", "/pricing/"]] as const) {
      await page.goto(path);
      await expect(page.getByRole("heading", { level: 1 })).toBeVisible();
      const benefit = page.getByRole("link", { name: /1 free social account.*Choose/ });
      for (const width of [1440, 390]) {
        await page.setViewportSize({ width, height: width === 390 ? 844 : 1080 });
        const view = width === 390 ? "mobile" : "desktop";
        await expect(benefit).toBeVisible();
        await expect(benefit).toHaveAttribute("href", /#social-accounts$/);
        // Bring lazy photos into view before recording the whole page.
        await page.evaluate(async () => {
          await document.fonts.ready;
          for (const img of document.images) {
            if (img.loading === "lazy" && img.offsetWidth) {
              img.scrollIntoView({ behavior: "instant" });
              await img.decode();
            }
          }
          window.scrollTo({ top: 0, behavior: "instant" });
        });
        await proof.dwell(800);
        await expect(page.getByRole("contentinfo")).toBeVisible();
        await proof.shot(`site-${name}-${view}`, { target: page.locator("body"), caption: `Full ${name} page on ${view}` });

        if (view === "mobile") {
          await benefit.evaluate((link) => link.scrollIntoView({ block: "center", behavior: "instant" }));
        } else if (name === "landing") {
          await page.setViewportSize({ width, height: 1180 });
          await page.locator("#pricing h2").evaluate((heading) => {
            window.scrollTo({ top: heading.getBoundingClientRect().top + scrollY - 112, behavior: "instant" });
          });
        }
        await proof.dwell(600);
        await expect(benefit).toBeInViewport();
        await proof.shot(`site-${name}-plans-${view}`, { caption: `Business includes one social account on the ${name} page` });
      }
      await page.setViewportSize({ width: 1440, height: 1080 });
      await page.getByRole("button", { name: "Monthly", exact: true }).first().click();
      await expect(benefit).toBeVisible();
      if (name === "pricing") {
        const row = page.getByRole("row").filter({ hasText: "LinkedIn and social accounts" });
        await expect(row).toContainText("1 included, $49/month per extra account");
        const height = await page.getByRole("table").first().evaluate((el) => Math.ceil(el.getBoundingClientRect().bottom + scrollY + 90));
        await page.setViewportSize({ width: 1440, height });
        await page.evaluate(() => window.scrollTo({ top: 0, behavior: "instant" }));
        await proof.dwell(600);
        await proof.shot("site-pricing-comparison", { caption: "Monthly plans and the price of extra accounts" });
        await page.setViewportSize({ width: 1440, height: 1080 });
        await benefit.click();
        await expect(page.getByRole("table").first()).toContainText("billed monthly");
        await expect(page.getByRole("strong").filter({ hasText: "Business includes one free social account" })).toBeInViewport();
      }
    }
  });
});
