import { expect, test } from "../lib/proof.ts";

test("sort inbox conversations and pick dates inside Filters", async ({ page, proof }) => {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  await page.goto("/app/unibox");
  const rows = page.getByRole("button").filter({ has: page.getByLabel("Conversation actions") });
  const filters = page.getByRole("dialog", { name: "Filters" });
  const trigger = page.getByRole("button", { name: /^Filters/ });
  const newest = /outbound at Emberly/;
  const oldest = /Delivery Status Notification/;
  await expect(rows.first()).toContainText(newest, { timeout: 30_000 });
  await proof.chapter("Inbox filters", "Sort the conversations, then choose a custom date range");
  await trigger.click();
  const sorted = page.waitForResponse((response) => {
    const url = new URL(response.url());
    return url.pathname === "/v1/unibox" && url.searchParams.get("sort") === "oldest";
  });
  await filters.getByRole("button", { name: "Oldest first" }).click();
  await expect(rows.first()).toContainText(oldest);
  // Use the seeded message's local day even when recording against an older stack.
  const { data } = await (await sorted).json() as { data: { subject: string; internal_date: string }[] };
  const start = new Date(data.find((row) => row.subject.includes("outbound at Cinderworks"))!.internal_date);
  await page.keyboard.press("Escape");
  await expect(filters).toBeHidden();
  await proof.shot("oldest-first", { caption: "The oldest conversation is first, with the sort shown below search" });

  await trigger.click();
  await filters.getByRole("button", { name: "Read", exact: true }).click();
  await expect(rows.first()).toContainText("Notes from the offsite");
  await filters.getByRole("button", { name: "All", exact: true }).click();
  await filters.getByRole("button", { name: "Custom", exact: true }).click();
  for (const label of ["Today", "Custom"]) {
    const button = filters.getByRole("button", { name: label, exact: true });
    expect(await button.evaluate((el) => el.scrollWidth <= el.clientWidth), `${label} fits`).toBe(true);
  }
  expect(await filters.evaluate((el) => el.scrollWidth <= el.clientWidth), "the panel fits").toBe(true);
  const from = filters.getByRole("button", { name: "From", exact: true });
  const calendar = page.getByRole("dialog", { name: "Choose date" });
  await from.click();
  await expect(calendar).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(calendar).toBeHidden();
  await expect(from).toBeFocused();
  await from.click();
  const today = new Date();
  const months = (today.getFullYear() - start.getFullYear()) * 12 + today.getMonth() - start.getMonth();
  for (let i = 0; i < months; i++) {
    await calendar.getByRole("button", { name: "Previous month" }).click();
  }
  const day = calendar.getByRole("button", { name: start.toLocaleDateString("en-US", { dateStyle: "long" }) });
  await expect(day).toBeInViewport();
  await proof.dwell();
  await proof.shot("custom-date", { caption: "The calendar opens above the filter panel" });
  await day.click();
  await expect(calendar).toBeHidden();
  await filters.getByRole("button", { name: "Until", exact: true }).click();
  if (months === 0) await expect(calendar.getByRole("button", { name: "Previous month" })).toBeDisabled();
  await calendar.getByRole("button", { name: "Today", exact: true }).click();
  await expect(calendar).toBeHidden();
  await expect(rows.first()).toContainText("outbound at Cinderworks");
  await expect(filters.getByRole("button", { name: /^Until,/ })).toBeFocused();
  await proof.shot("date-range", { caption: "The oldest conversation in the selected range appears first" });
  await filters.getByRole("button", { name: "Clear all" }).click();
  await expect(rows.first()).toContainText(newest);
  await expect(filters.getByRole("button", { name: "Newest first" })).toHaveAttribute("aria-pressed", "true");
  await page.setViewportSize({ width: 320, height: 568 });
  await filters.getByRole("button", { name: "Custom", exact: true }).click();
  await expect(from).toBeInViewport();
  expect(await filters.evaluate((el) => el.scrollWidth <= el.clientWidth), "the panel fits on a phone").toBe(true);
  await from.click();
  await expect(calendar).toBeInViewport({ ratio: 0.99 });
  await expect(calendar.getByRole("button", { name: "Today", exact: true })).toBeEnabled();
  await proof.dwell();
  await proof.shot("date-phone", { caption: "The date picker stays within a 320 × 568 phone screen" });
  await calendar.getByRole("button", { name: "Today", exact: true }).click();
  await expect(calendar).toBeHidden();
  await expect(filters.getByRole("button", { name: /^From,/ })).toBeFocused();
});
