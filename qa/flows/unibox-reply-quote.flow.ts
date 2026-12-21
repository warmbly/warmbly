import { expect, test } from "../lib/proof.ts";

test("reply with the answered message quoted underneath, like a mail client", async ({ page, proof }) => {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  await page.goto("/app/unibox");
  const rows = page.getByRole("button").filter({ has: page.getByLabel("Conversation actions") });
  const thread = rows.filter({ hasText: "Lumina Labs" }).first();
  await expect(thread).toBeVisible({ timeout: 30_000 });
  await thread.click();
  await expect(page.getByLabel("Conversation messages")).toBeVisible();
  await proof.chapter("Reply", "Press r to answer the newest message, with it quoted underneath");

  await page.keyboard.press("r");
  const body = page.getByRole("textbox", { name: "Reply" });
  await expect(body).toBeFocused();
  // Typed on the page, not into the field: every letter must land in the reply, none on a shortcut.
  const words = "Thanks Mira, Thursday afternoon works for us. See you then!";
  await page.keyboard.type(words, { delay: 60 });
  await expect(body).toHaveValue(words);
  await expect(page.getByText("Reply all", { exact: true })).toHaveCount(0);
  const trimmed = page.getByRole("button", { name: "Show trimmed content" });
  await expect(trimmed).toBeVisible();
  await proof.shot("reply-trimmed", { caption: "The quote sits behind ••• under the reply, as Gmail trims it" });

  await trimmed.click();
  await expect(page.getByText(/^On .+ wrote:$/)).toBeVisible();
  await expect(page.getByRole("button", { name: "Hide trimmed content" })).toHaveAttribute("aria-expanded", "true");
  await proof.dwell();
  await proof.shot("reply-quoted", { caption: "Expanded: the attribution line and the message that goes out quoted" });

  await page.getByRole("button", { name: "Remove the quoted message" }).click();
  const include = page.getByRole("button", { name: "Include the original message" });
  await expect(include).toBeVisible();
  await proof.shot("quote-removed", { caption: "Removed: the reply goes out on its own" });
  await include.click();
  await expect(trimmed).toBeVisible();
  await proof.dwell();
});

test("reply all reaches the sender and everyone else on the message", async ({ page, proof }) => {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  // The seed has no message to several people, so Mira's copies Ben in the browser response only.
  await page.route(/\/v1\/unibox\/[0-9a-f-]{36}$/, async (route) => {
    const response = await route.fetch();
    const json = await response.json();
    const fromMira = Array.isArray(json?.from) && json.from.some((a: string) => a.includes("mira.kovacs@"));
    await route.fulfill({ response, json: fromMira ? { ...json, cc: ["Ben Ortiz <ben.ortiz@lumina-labs.test>"] } : json });
  });
  await page.goto("/app/unibox");
  const rows = page.getByRole("button").filter({ has: page.getByLabel("Conversation actions") });
  const thread = rows.filter({ hasText: "Lumina Labs" }).first();
  await expect(thread).toBeVisible({ timeout: 30_000 });
  await thread.click();
  const replyAll = page.getByRole("button", { name: "Reply all", exact: true }).last();
  await expect(replyAll).toBeVisible();
  await proof.chapter("Reply all", "Mira copied Ben, so Reply all appears next to Reply and Forward");
  await proof.shot("reply-all-offered", { caption: "Reply all is offered because the message reached more than its sender" });

  await page.keyboard.press("a");
  await expect(page.getByText("Reply all", { exact: true }).first()).toBeVisible();
  await expect(page.getByRole("button", { name: /^Remove .*mira\.kovacs@lumina-labs\.test/ })).toHaveCount(1);
  await expect(page.getByRole("button", { name: /^Remove .*ben\.ortiz@lumina-labs\.test/ })).toHaveCount(1);
  await expect(page.getByRole("button", { name: /^Remove .*dev\.send@warmbly\.test/ })).toHaveCount(0);
  await proof.dwell();
  await proof.shot("reply-all-recipients", { caption: "Mira in To and Ben kept in Cc; your own mailbox is left out" });
});
