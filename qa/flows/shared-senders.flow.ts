import { expect, test } from "../lib/proof.ts";

test("share a sender automatically and preview a campaign override", async ({ page, proof }) => {
  // Report the product tour as finished, so a freshly seeded account never covers the page with it.
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });

  await page.goto("/app/campaigns");
  const row = page.getByRole("link", { name: /RevOps outreach - July/ }).first();
  await row.click();
  await page.getByRole("main").getByRole("link", { name: "Settings", exact: true }).click();
  const open = page.getByRole("button", { name: "Shared senders", exact: true });
  await open.click();
  const panel = page.locator("#capacity");
  const normal = panel.getByRole("radio", { name: "Normal" });
  const smart = panel.getByRole("radio", { name: /^Smart/ });
  const forecast = panel.getByText(/emails? expected today/);
  await expect(normal).toHaveAttribute("aria-checked", "true");
  await expect(smart).toHaveAttribute("aria-checked", "true");
  await expect(forecast).toBeVisible();
  await proof.shot("shared-senders-default", { caption: "Smart sharing and normal priority on an existing campaign" });

  await panel.getByRole("radio", { name: "High" }).click();
  const weighted = panel.getByRole("radio", { name: /^Weighted/ });
  await weighted.click();
  const weight = panel.getByLabel("Relative weight");
  const originalWeight = await weight.inputValue();
  await weight.fill("70");
  await weight.blur();
  await expect(forecast).toBeVisible();
  await panel.getByRole("button", { name: /@/ }).first().click();
  await expect(panel.getByText("Upcoming sends")).toBeVisible();
  await proof.shot("shared-senders-preview", { caption: "Review the mailbox forecast and queue before saving a custom weight" });

  const campaignId = new URL(page.url()).pathname.split("/campaigns/")[1].split("/")[0];
  const saveAndReopen = async () => {
    const reset = page.getByRole("button", { name: "Reset", exact: true });
    await expect(reset).toBeVisible();
    const saved = page.waitForResponse((response) =>
      response.request().method() === "PATCH" && new URL(response.url()).pathname.endsWith(`/v1/campaigns/${campaignId}`));
    await page.getByRole("button", { name: "Save changes", exact: true }).click();
    const response = await saved;
    expect(response.ok()).toBe(true);
    expect(await response.json()).toMatchObject(response.request().postDataJSON());
    await expect(reset).toBeHidden();
    await page.reload();
    await open.click();
  };
  await saveAndReopen();
  await expect(weighted).toHaveAttribute("aria-checked", "true");
  await expect(weight).toHaveValue("70");
  await expect(panel.getByRole("radio", { name: "High" })).toHaveAttribute("aria-checked", "true");
  await expect(forecast).toBeVisible();
  await proof.shot("shared-senders-saved", { caption: "The updated priority and weight survive a reload" });

  await weight.fill(originalWeight);
  await weight.blur();
  await normal.click();
  await smart.click();
  await saveAndReopen();
  await expect(normal).toHaveAttribute("aria-checked", "true");
  await expect(smart).toHaveAttribute("aria-checked", "true");
});
