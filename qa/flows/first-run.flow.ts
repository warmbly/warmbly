import { expect, test } from "../lib/proof.ts";

// A self-host is invite only after its first account: run with DISABLE_REGISTRATION=false.
test.use({ signedIn: false });

test("from a new address to the first mailbox", async ({ page, proof }) => {
  test.setTimeout(120_000);
  // The lite stack is a self-host; the hosted start screen is what most people meet.
  await page.route("**/v1/auth/instance", (r) => r.fulfill({ json: { self_hosted: false, update_available: false } }));
  await page.route("**/v1/auth/config", async (r) => {
    const response = await r.fetch();
    await r.fulfill({ response, json: { ...await response.json(), self_hosted: false } });
  });

  await page.goto("/auth/register");
  await page.getByPlaceholder("name@company.com").fill(`mia@north-star-${Date.now()}.test`);
  await page.getByRole("button", { name: "Continue", exact: true }).click();
  await page.getByRole("button", { name: /^Use \d{6}$/ }).click();
  await expect(page).toHaveURL(/\/onboarding/, { timeout: 20_000 });
  const workspace = page.getByLabel("Workspace name");
  await expect(workspace).toHaveValue(/^North Star/);
  await proof.chapter("First run", "Two short steps, then one question");
  await page.getByLabel("First name").fill("Mia");
  await page.getByLabel("Last name").fill("Hart");
  await workspace.fill("North Star");
  await proof.dwell();
  await proof.shot("first-run-name", { caption: "Your name and the workspace on one screen, suggested from a company address" });
  await page.getByRole("button", { name: "Continue", exact: true }).click();
  await expect(page.getByText("What best describes you?")).toBeVisible();
  await page.getByRole("button", { name: "Founder" }).click();
  await page.getByRole("button", { name: "2-10" }).click();
  await page.getByRole("button", { name: "Google", exact: true }).click();
  await proof.shot("first-run-questions", { caption: "Then three quick questions" });
  await page.getByRole("button", { name: "Get started" }).click();

  await expect(page).toHaveURL(/\/app\/emails/, { timeout: 20_000 });
  await expect(page.getByRole("heading", { name: "Welcome, Mia" })).toBeVisible({ timeout: 20_000 });
  // The new name is there at once, not after a reload.
  await expect(page.getByRole("button", { name: /North Star/ })).toBeVisible();
  await expect(page.getByRole("navigation", { name: "Tour chapters" })).toHaveCount(0);
  // The lite stack runs no realtime service, so the connection is set by hand.
  await page.evaluate(async () => {
    const { useAppStore } = await import(/* @vite-ignore */ "/src/stores/index.ts" as string);
    useAppStore.setState({ setConnectionStatus: () => {}, setConnectionQuality: () => {}, connectionStatus: "connected", connectionQuality: "good" });
  });
  await proof.dwell();
  await proof.shot("start-screen", { caption: "The dashboard opens on one question; the tour waits to be asked for" });

  await page.getByRole("group", { name: "Connect a mailbox" }).getByRole("button", { name: "Other" }).click();
  await expect(page.getByText("Any provider via SMTP / IMAP")).toBeVisible();
  await proof.dwell(500);
  await proof.shot("start-connect", { caption: "A provider opens its own form" });
  await page.keyboard.press("Escape");
  await expect(page.getByText("Any provider via SMTP / IMAP")).toHaveCount(0);

  await page.getByRole("button", { name: /Let your AI agent do it/ }).click();
  await expect(page.getByRole("dialog", { name: "AI agents" })).toBeVisible();
  await proof.dwell(500);
  await proof.shot("start-agent", { caption: "Or hand the setup to an AI agent" });
  await page.keyboard.press("Escape");

  await page.getByRole("button", { name: /Look around first/ }).click();
  await expect(page.getByRole("button", { name: "Show me around" })).toBeVisible();
  await proof.dwell(500);
  await proof.shot("start-tour", { caption: "The tour, when asked for" });
  await page.keyboard.press("Escape");
  await expect(page.getByRole("button", { name: "Show me around" })).toHaveCount(0);

  await page.setViewportSize({ width: 390, height: 844 });
  await proof.dwell(500);
  expect(await page.locator("body").evaluate((b) => b.scrollWidth <= b.clientWidth)).toBe(true);
  await proof.shot("start-phone", { caption: "The start screen on a phone" });
  await page.setViewportSize({ width: 1920, height: 1080 });
  await page.evaluate(async () => {
    const { useAppStore } = await import(/* @vite-ignore */ "/src/stores/index.ts" as string);
    useAppStore.getState().setTheme("dark");
  });
  await proof.dwell();
  await proof.shot("start-dark", { caption: "And in the dark theme" });
});
