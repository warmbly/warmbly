import { expect, test } from "../lib/proof.ts";

test.use({ seed: "sandbox" });

// The sandbox sends Diana's last step after startup. Record once the sender has synced Sent.
test("read the email sent to a campaign lead from Activity", async ({ page, proof }) => {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  await page.goto("/app/campaigns/44444444-aaaa-0000-0000-000000000001/leads");
  const search = page.getByPlaceholder("Search leads…");
  await expect(search).toBeVisible({ timeout: 30_000 });
  await search.pressSequentially("diana.fox", { delay: 60 });
  const lead = page.getByRole("row", { name: /Diana Fox/ });
  await expect(lead).toBeVisible();
  await proof.chapter("Lead history", "Read the saved email from the sending mailbox");
  await lead.click();
  await page.getByRole("button", { name: "Activity", exact: true }).click();
  const sent = page.getByRole("button", { name: /Email sent.*Closing the loop.*View email/ });
  await expect(sent).toBeVisible();
  await sent.click();
  const copy = page.getByRole("region", { name: "Sent email" });
  await expect(copy.getByRole("heading", { name: "Closing the loop" })).toBeVisible({ timeout: 45_000 });
  await expect(copy).toContainText("diana.fox@globex.test");
  const body = copy.getByTitle("Message body").contentFrame().locator("body");
  await expect(body).toContainText("Hi Diana");
  await expect(body).toContainText("Sounds like the timing is off");
  await expect(body.locator("a[href]")).toHaveCount(0);
  await copy.scrollIntoViewIfNeeded();
  await proof.dwell();
  await proof.shot("sent-email", { caption: "The sent subject, recipients and personalized message in the lead’s activity" });
});
