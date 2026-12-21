import { expect, test } from "../lib/proof.ts";

const CAMPAIGN = "dddd0d00-0000-0000-0000-000000000001";

test("record a reply from a colleague, pause the lead and undo the reply", async ({ page, proof }) => {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  await page.goto(`/app/campaigns/${CAMPAIGN}/leads`);
  const search = page.getByPlaceholder("Search leads…");
  await expect(search).toBeVisible({ timeout: 30_000 });
  await search.fill("talia.reyes");
  const lead = page.getByRole("row", { name: /Talia Reyes/ });
  const mark = lead.getByRole("button", { name: "Mark as replied" });
  await expect(lead.getByRole("button", { name: "Pause lead", exact: true })).toBeVisible();
  await proof.chapter("Mark as replied", "A colleague answered from a different email address");
  await mark.click();
  const dialog = page.getByRole("dialog", { name: "Mark as replied" });
  await dialog.getByRole("button", { name: "Email", exact: true }).click();
  const note = "A colleague replied from another address and will coordinate the call.";
  await dialog.getByLabel("Note (optional)").fill(note);
  await expect(dialog.getByRole("combobox")).toHaveValue("campaign");
  await proof.dwell();
  await proof.shot("external-reply", { caption: "Record the email and stop follow-ups in this campaign by default" });
  await dialog.getByRole("button", { name: "Mark as replied" }).click();
  const badge = lead.getByRole("button", { name: /Replied · Email/ });
  await expect(badge).toBeVisible();
  await expect(lead.getByRole("button", { name: "Resume lead" })).toBeVisible();
  await proof.dwell();
  await proof.shot("external-reply-paused", { caption: "The lead is paused and the badge shows how they replied" });
  await badge.click();
  const recorded = page.getByRole("dialog", { name: "Replied · Email" });
  await expect(recorded).toContainText(note);
  await proof.dwell();
  await proof.shot("external-reply-undo", { caption: "Review the note and undo a reply recorded by mistake" });
  await page.keyboard.press("Escape");
  await expect(recorded).toBeHidden();

  // Show the saved record with the viewer preset in the dashboard.
  await page.route("**/v1/organization", async (route) => {
    const response = await route.fetch();
    const orgs = await response.json();
    for (const membership of orgs.data) {
      membership.role = "member";
      membership.permissions = (1 << 10) | (1 << 11) | (1 << 5);
    }
    await route.fulfill({ response, json: orgs });
  });
  await page.reload();
  await search.fill("talia.reyes");
  await lead.getByRole("button", { name: /Replied · Email. View details/ }).click();
  await expect(recorded).toContainText(note);
  await expect(recorded.getByRole("button", { name: "Undo reply" })).toHaveCount(0);
  await proof.shot("external-reply-viewer", { caption: "A read-only teammate can see the saved reply without an undo action" });
  await page.unroute("**/v1/organization");
  await page.reload();
  await search.fill("talia.reyes");
  await badge.click();
  await recorded.getByRole("button", { name: "Undo reply" }).click();
  await expect(mark).toBeVisible();
  await expect(lead.getByRole("button", { name: "Pause lead", exact: true })).toBeVisible();
  await proof.dwell();
});
