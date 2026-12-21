import { env } from "../lib/env.ts";
import { expect, test } from "../lib/proof.ts";

test.use({ seed: "sandbox" });
test.skip(env.mode !== "sandbox", "Send only through this worktree's sandbox Mailpit.");

test.beforeEach(async ({ page }) => {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
});

test("filter email conversations by campaign", async ({ page, proof }) => {
  const name = "Agency partnerships";
  const campaign = "44444444-aaaa-0000-0000-000000000002";
  await page.goto("/app/unibox/all");
  const rows = page.getByRole("button").filter({ has: page.getByLabel("Conversation actions") });
  const filters = page.getByRole("dialog", { name: "Filters" });
  await expect(rows.first()).toBeVisible({ timeout: 30_000 });
  await proof.chapter("Campaign replies", "Find conversations that belong to a campaign");
  await page.getByRole("button", { name: /^Filters/ }).click();
  const pick = filters.getByRole("button", { name: /All campaigns/ });
  await pick.click();
  const menu = page.getByRole("menu", { name: "Campaigns" });
  await expect(menu).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(menu).toBeHidden();
  await expect(pick).toBeFocused();
  await pick.click();
  await menu.getByPlaceholder("Search campaigns…").pressSequentially("Agency", { delay: 60 });
  const choice = menu.getByRole("menuitem", { name });
  await expect(choice).toBeVisible();
  await proof.shot("campaign-picker", { caption: "Search for a campaign without leaving inbox filters" });
  const filtered = page.waitForResponse((response) => {
    const url = new URL(response.url());
    return url.pathname === "/v1/unibox" && url.searchParams.get("campaign_id") === campaign;
  });
  await choice.click();
  const { data } = await (await filtered).json() as {
    data: { campaign_id: string; message_count: number; subject: string; from_addr: string[] }[];
  };
  expect(data.length).toBeGreaterThan(0);
  expect(data.every((m) => m.campaign_id === campaign)).toBe(true);
  await expect(menu).toBeHidden();
  await expect(filters).toBeVisible();
  await page.keyboard.press("Escape");
  await expect(filters).toBeHidden();
  await expect(rows.first()).toContainText(name);
  await expect(rows.filter({ hasNotText: name })).toHaveCount(0);
  await proof.shot("campaign-matches", { caption: "Campaign names appear beside the senders in the matching conversations" });

  // The sandbox worker syncs the campaign's sent copy and the reply separately.
  const match = data.find((m) => m.message_count === 2 && !m.from_addr[0].includes("@sunrise.test"));
  if (!match) throw new Error("Wait for a two-message Agency partnerships conversation to sync in All mail.");
  // Use real cursor pages with one message each and interrupt the first continuation.
  let interrupt = true;
  const reads: { email_ids: string[]; thread_ids: string[] }[] = [];
  page.on("request", (request) => {
    if (request.method() === "PATCH" && new URL(request.url()).pathname === "/v1/unibox/seen") {
      reads.push(request.postDataJSON());
    }
  });
  await page.route("**/v1/unibox/thread?*", async (route) => {
    const url = new URL(route.request().url());
    if (interrupt && url.searchParams.has("cursor")) {
      await route.fulfill({ status: 503, json: { message: "Temporarily unavailable" } });
      return;
    }
    url.searchParams.set("limit", "1");
    const response = await route.fetch({ url: url.href });
    await route.fulfill({ response });
  });
  const threadPage = async (continuation: boolean) => {
    const response = await page.waitForResponse((response) => {
      const url = new URL(response.url());
      return response.ok() && url.pathname === "/v1/unibox/thread" && url.searchParams.has("cursor") === continuation;
    });
    const { data } = await response.json() as {
      data: { id: string; message_id: string; from_addr: string[]; to_addr: string[]; seen: boolean }[];
    };
    expect(data).toHaveLength(1);
    return data[0];
  };
  const conversation = rows.filter({ hasText: match.subject }).first();
  const first = threadPage(false);
  await conversation.click();
  const original = await first;
  const articles = page.getByRole("region", { name: "Conversation messages" }).getByRole("article");
  const footerReply = page.getByRole("button", { name: "Reply", exact: true });
  await expect(articles).toHaveCount(1);
  await expect(footerReply).toBeHidden();
  const loadNewer = page.getByRole("button", { name: "Load newer messages" });
  await loadNewer.click();
  const retry = page.getByRole("button", { name: "Try again", exact: true });
  await expect(retry).toBeVisible({ timeout: 20_000 });
  await expect(articles.first()).toBeVisible();
  await expect(footerReply).toBeHidden();
  expect(reads.every((r) => !r.thread_ids.length && r.email_ids.every((id) => id === original.id))).toBe(true);
  await proof.shot("campaign-retry", { caption: "Keep reading the first page while the next page is unavailable" });
  interrupt = false;
  const second = threadPage(true);
  await retry.click();
  const answer = await second;
  await expect(articles).toHaveCount(2);
  await expect(retry).toBeHidden();
  if (!answer.seen) await expect.poll(() => reads.flatMap((r) => r.email_ids)).toContain(answer.id);
  expect(reads.every((r) => !r.thread_ids.length)).toBe(true);

  const markedUnread = page.waitForResponse((response) =>
    new URL(response.url()).pathname === "/v1/unibox/seen" && response.request().postDataJSON().seen === false);
  await page.getByRole("button", { name: "Mark as unread", exact: true }).click();
  expect((await markedUnread).ok()).toBe(true);
  await expect(articles).toHaveCount(0);
  reads.length = 0;
  await conversation.click();
  await expect(loadNewer).toBeVisible();
  await expect(articles).toHaveCount(1);
  await expect(footerReply).toBeHidden();
  await proof.shot("campaign-reopen", { caption: "Opening the conversation again keeps its newer reply unread" });
  expect(reads).toHaveLength(0);
  const newer = threadPage(true);
  await loadNewer.click();
  expect(await newer).toMatchObject({ id: answer.id, seen: false });
  await expect.poll(() => reads.flatMap((r) => r.email_ids)).toContain(answer.id);
  expect(reads.every((r) => !r.thread_ids.length)).toBe(true);
  const reply = page.getByRole("article").getByRole("button", { name: "Reply to this message", exact: true });
  const preview = page.getByRole("region", { name: "Quoted history" });
  const close = page.getByRole("button", { name: "Close composer, keeping the draft" });
  await footerReply.click();
  const expand = page.getByRole("button", { name: "Show trimmed content" });
  await expect(expand).toHaveAccessibleDescription("All recipients will see 2 quoted messages");
  await expand.click();
  await expect(preview).toContainText(answer.from_addr[0]);
  await expect(preview).toContainText(original.from_addr[0]);
  await proof.shot("campaign-history", { caption: "The reply quotes both the incoming email and the campaign message it answered" });
  await close.click();
  await expect(close).toBeHidden();
  await reply.first().click();
  const recipient = original.to_addr[0].replace(/^.*<([^>]+)>$/, "$1");
  await expect(page.getByRole("button", { name: `Remove ${recipient}`, exact: true })).toBeVisible();
  await expand.click();
  await expect(preview).toContainText(original.from_addr[0]);
  await expect(preview).not.toContainText(answer.from_addr[0]);
  await close.click();
  await expect(close).toBeHidden();
  await reply.last().click();
  await page.getByRole("button", { name: "Cc", exact: true }).click();
  const cc = page.getByPlaceholder("Add Cc recipients");
  await cc.fill("claire.dubois@sunrise.test");
  await cc.press("Enter");
  const note = "I’ve copied Claire so she can follow our partnership conversation.";
  await page.getByRole("textbox", { name: "Reply", exact: true }).fill(note);
  await expect(expand).toHaveText("All recipients will see 2 quoted messages");
  await expand.click();
  await expect(preview).toContainText(original.from_addr[0]);
  await proof.shot("campaign-cc", { caption: "Claire receives the earlier campaign email along with this reply" });
  const queued = page.waitForResponse((response) =>
    new URL(response.url()).pathname === "/v1/unibox/reply" && response.request().method() === "POST");
  await page.getByRole("button", { name: "Send", exact: true }).click();
  const response = await queued;
  expect(response.ok()).toBe(true);
  expect(response.request().postDataJSON()).toMatchObject({
    body_plain: note, cc: ["claire.dubois@sunrise.test"], in_reply_to: [answer.message_id],
    quote_message_id: answer.id, quote_history_ids: [original.id],
  });
  await expect(close).toBeHidden();
  await page.getByRole("button", { name: "Close conversation", exact: true }).click();
  await expect(reply).toHaveCount(0);
  await page.reload();
  const clear = page.getByRole("button", { name: /Remove filter Campaign · Agency partnerships/ });
  await expect(clear).toBeVisible();
  await expect(rows.first()).toContainText(name);
  await page.setViewportSize({ width: 320, height: 568 });
  await page.getByRole("button", { name: /^Filters/ }).click();
  await filters.getByRole("button", { name: /Campaign · Agency partnerships/ }).click();
  await expect(menu).toBeInViewport({ ratio: 0.99 });
  await expect(choice).toBeInViewport();
  await proof.shot("campaign-phone", { caption: "The campaign picker fits a small phone screen" });
  await page.keyboard.press("Escape");
  await expect(menu).toBeHidden();
  await page.keyboard.press("Escape");
  await expect(filters).toBeHidden();
  await clear.click();
  await expect(rows.filter({ hasNotText: name }).first()).toBeVisible();
});

test("preview quoted history and copy a colleague on a reply", async ({ page, proof }) => {
  await page.goto("/app/unibox/inbox/sbx-thread-northwind");
  const incoming = page.getByRole("article").filter({ hasText: "Aiden Park" }).first();
  await expect(incoming).toBeVisible({ timeout: 30_000 });
  await proof.chapter("Reply with context", "Check what a new Cc recipient will receive");
  await incoming.getByRole("button", { name: "Reply to this message", exact: true }).click();
  await page.getByRole("button", { name: "Cc", exact: true }).click();
  const cc = page.getByPlaceholder("Add Cc recipients");
  await cc.fill("claire.dubois@sunrise.test");
  await cc.press("Enter");
  const note = "Thanks, Aiden. I’ve copied Claire so we can share the overview.";
  await page.getByPlaceholder(/Write your reply/).fill(note);
  const include = page.getByRole("button", { name: "Include the original message" });
  const expand = page.getByRole("button", { name: "Show trimmed content" });
  const preview = page.getByRole("region", { name: "Quoted history" });
  const quotedBody = preview.frameLocator('iframe[title="Message body"]').locator("body");
  await expand.click();
  await expect(quotedBody).toContainText("This is timely.");
  await expect(preview).toContainText("Aiden Park");
  await proof.shot("reply-preview", { caption: "Review the quoted text below the sending mailbox’s signature" });
  await page.getByRole("button", { name: "Remove the quoted message" }).click();
  await expect(preview).toBeHidden();
  await page.reload();
  await expect(include).toBeVisible();
  await expect(page.getByPlaceholder(/Write your reply/)).toHaveValue(note);
  const send = page.getByRole("button", { name: "Send", exact: true });
  const replyRequest = () => page.waitForResponse((r) =>
    new URL(r.url()).pathname === "/v1/unibox/reply" && r.request().method() === "POST");
  const withoutQuote = replyRequest();
  await send.click();
  const queued = await withoutQuote;
  expect(queued.ok()).toBe(true);
  expect(queued.request().postDataJSON().body_plain).toEqual(note);
  expect(queued.request().postDataJSON()).not.toHaveProperty("quote_message_id");
  await expect(send).toBeHidden();
  await page.getByRole("button", { name: "Cancel", exact: true }).click();
  await expect(page.getByPlaceholder(/Write your reply/)).toHaveValue(note);
  await expect(include).toBeVisible();
  await expect(page.getByRole("button", { name: "Remove claire.dubois@sunrise.test" })).toBeVisible();
  await include.click();
  await page.setViewportSize({ width: 360, height: 640 });
  await expect(preview).toBeHidden();
  await expand.click();
  await preview.scrollIntoViewIfNeeded();
  await expect(quotedBody).toContainText("This is timely.");
  await expect(send).toBeInViewport({ ratio: 0.99 });
  expect(await preview.evaluate((el) => el.scrollWidth <= el.clientWidth)).toBe(true);
  await proof.shot("reply-phone", { caption: "The quote wraps and Send stays within reach on a phone" });
  const sent = replyRequest();
  await send.click();
  const response = await sent;
  expect(response.ok()).toBe(true);
  const request = response.request().postDataJSON();
  expect(request.cc).toEqual(["claire.dubois@sunrise.test"]);
  expect(request.in_reply_to).toEqual(["<sbx-northwind-reply@northwind.test>"]);
  expect(request.body_plain).toEqual(note);
  expect(request.quote_message_id).toEqual("77777777-aaaa-0000-0000-000000000001");
  expect(request).not.toHaveProperty("quote_history_ids");
  await expect(send).toBeHidden();
});
