import { expect, test } from "../lib/proof.ts";

const RECIPIENT = "jonas@acme-robotics.test";
const SUBJECT = "A thought about Acme Robotics' new line";

test.skip(
  process.env.QA_CONTROLPLANE_FIXTURES !== "1",
  "Apply qa/fixtures/controlplane-review.sql after campaign-review.sql to this stack's database and set QA_CONTROLPLANE_FIXTURES=1.",
);

test("review a recipient-level draft in the shared queue", async ({ page, proof }) => {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });

  await page.goto("/app/review");
  await expect(page.getByText("Approve exact recipient content before it can send")).toBeVisible();
  await expect(page.getByPlaceholder("Search recipient, company, or subject…")).toBeVisible();

  const row = page.getByRole("row").filter({ hasText: RECIPIENT });
  await expect(row).toBeVisible();
  await expect(row.getByText(SUBJECT)).toBeVisible();
  await expect(row.getByText("passed")).toBeVisible();
  await expect(row.getByText("Pending")).toBeVisible();
  await proof.chapter("Review queue", "Recipient drafts, quality, and approval state in one place");
  await proof.shot("review-queue", { caption: "The queue shows each recipient's content and current review state" });

  await row.click();
  await expect(page.getByRole("heading", { name: RECIPIENT })).toBeVisible();
  await expect(page.getByText("We noticed Acme Robotics opened a second assembly line.")).toBeVisible();
  await expect(page.getByText("Not releasable")).toBeVisible();
  await proof.dwell();
  await proof.shot("draft-detail", { caption: "The exact recipient draft, quality result, and release checks stay together" });
});
