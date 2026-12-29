import { expect, test } from "../lib/proof.ts";

test("first conversations, managed provider selection and dedicated seed inboxes", async ({ page, proof }) => {
  // The local stack has no hosted pool. Illustrate availability and receipts without sending mail.
  const families = [
    { family: "google_workspace", label: "Google Workspace", seeds: 4 },
    { family: "microsoft365", label: "Microsoft 365", seeds: 4 },
  ];
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  await page.route("**/v1/placement/overview*", async (route) => {
    const response = await route.fetch();
    const { data } = await response.json();
    await route.fulfill({ response, json: { data: {
      ...data,
      managed_enabled: true,
      managed: { panel: "managed", available: true, seeds: 8, families, metered: false },
      panels: [
        { panel: "instance", available: true, seeds: 8, families, metered: true },
        { panel: "workspace", available: true, seeds: 1, families: [{ ...families[0], seeds: 1 }], metered: false },
      ],
      workspace_seeds: 1,
    } } });
  });
  await page.route("**/v1/placement/seeds", async (route) => {
    const response = await route.fetch();
    const { data } = await response.json();
    const seed = {
      email_account_id: "00000000-0000-4000-8000-000000000001", email: "check@birch.example",
      seed: true, family: "google_workspace", label: "Google Workspace", status: "active", provider: "gmail",
    };
    await route.fulfill({ response, json: { data: [...data, seed] } });
  });
  await page.route("**/v1/analytics/warmup/placement?*", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), first_conversations: [
      { group: "google", sent: 40, inbox: 32, tabs: 4, spam: 2, other: 1, unobserved: 1 },
      { group: "microsoft", sent: 24, inbox: 18, tabs: 2, spam: 1, other: 1, unobserved: 2 },
    ] } });
  });

  await page.goto("/app/placement");
  await page.getByRole("button", { name: "Automatic insights" }).click();
  await expect(page.getByRole("heading", { name: "First conversations" })).toBeVisible();
  await expect(page.getByText("64 warmup openers")).toBeVisible();
  await proof.chapter("Automatic insights", "Sample first conversations from warmup, with no extra sends.");
  await proof.shot("first-conversations", { caption: "The first observed folder for each new mailbox pair, grouped by receiving provider. All counts in this walkthrough are illustrative." });

  await page.getByRole("button", { name: /Seed inboxes/ }).click();
  await expect(page.getByRole("switch", { name: "Stop using check@birch.example as a seed" })).toBeChecked();
  await proof.shot("seed-inboxes", { caption: "The workspace still manages its own dedicated seed inboxes." });

  await page.getByRole("button", { name: "New test", exact: true }).click();
  const dialog = page.getByRole("dialog", { name: "New placement test" });
  await expect(dialog.getByRole("radio", { name: /Managed network/ })).toBeChecked();
  await expect(dialog.getByRole("button", { name: "Send 8 emails" })).toBeVisible();
  await proof.chapter("Managed network", "Sample availability for both providers. This walkthrough stops before sending.");
  await proof.shot("managed-both", { caption: "One test sends four individual emails to Google Workspace and four to Microsoft 365." });

  await dialog.getByRole("radiogroup", { name: "Receiving providers" }).getByRole("radio", { name: /Google Workspace/ }).click();
  await expect(dialog.getByRole("button", { name: "Send 4 emails" })).toBeVisible();
  await dialog.getByLabel("Subject", { exact: true }).fill("Planning next quarter");
  await dialog.getByLabel("Plain-text message").fill("Which topics would you like to cover in the next planning session?");
  await expect(dialog.getByLabel("Gap between emails (minutes)")).toHaveValue("10");
  await dialog.getByText(/Sending takes about 32 minutes/).scrollIntoViewIfNeeded();
  await proof.shot("managed-single", { caption: "Choosing Google Workspace reduces the run to four emails. The sender reviews the plain text, interval and estimated duration." });

  await dialog.getByRole("radio", { name: /Your seed inboxes/ }).click();
  await dialog.getByText("check@birch.example", { exact: true }).click();
  await expect(dialog.getByText("1 chosen, each gets a copy")).toBeVisible();
  await proof.shot("dedicated-seed", { caption: "Choosing Your seed inboxes brings back individual seed selection and the dedicated test editor." });
  await proof.dwell();
});
