import { expect, test } from "../lib/proof.ts";

const CAMPAIGN = "dddd0d00-0000-0000-0000-000000000001";

test("the campaign leads toolbar wraps below the tabs on a narrower window instead of covering them", async ({ page, proof }) => {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  await page.goto(`/app/campaigns/${CAMPAIGN}/leads`);
  // The recorder only takes 1920px frames, so a zoomed page stands in for the ~1340px window the toolbar outgrew.
  await page.evaluate(() => document.documentElement.style.setProperty("zoom", "1.43"));
  const search = page.getByPlaceholder("Search leads…");
  await expect(search).toBeVisible({ timeout: 30_000 });
  const tab = page.getByRole("link", { name: "Leads", exact: true }).or(page.getByRole("tab", { name: "Leads" })).first();
  await expect(tab).toBeVisible();
  const tabBox = (await tab.boundingBox())!;
  const width = await page.evaluate(() => window.innerWidth);
  for (const control of [search, page.getByRole("button", { name: "Export" }), page.getByRole("button", { name: "Add lead" })]) {
    const box = (await control.boundingBox())!;
    expect(box.y, "a toolbar control starts below the tab bar").toBeGreaterThanOrEqual(tabBox.y + tabBox.height);
    expect(box.x + box.width, "a toolbar control fits the window").toBeLessThanOrEqual(width);
  }
  await proof.chapter("Leads", "The toolbar grows a row when its buttons do not fit on one");
  await proof.dwell();
  await proof.shot("leads-toolbar", { caption: "On a narrower window the leads toolbar wraps onto a second row, below the tabs" });
});
