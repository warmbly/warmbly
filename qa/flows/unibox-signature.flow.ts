import type { Page } from "@playwright/test";
import { expect, test } from "../lib/proof.ts";

const LOGO = `data:image/svg+xml;base64,${Buffer.from(
  '<svg xmlns="http://www.w3.org/2000/svg" width="96" height="96"><rect width="96" height="96" rx="16" fill="#0f766e"/><path d="M24 30l24 42 24-42" fill="none" stroke="#fff" stroke-width="10" stroke-linejoin="round" stroke-linecap="round"/></svg>',
).toString("base64")}`;

const row = (icon: string, text: string, href: string) => `
        <tr>
          <td style="padding:2px 8px 2px 0;color:#0f766e">
            ${icon}
          </td>
          <td style="padding:2px 0">
            <a href="${href}" style="color:#334155;text-decoration:none">${text}</a>
          </td>
        </tr>`;

const SIGNATURE = `
<table cellpadding="0" cellspacing="0" style="font-family:Arial,sans-serif;font-size:13px;color:#334155">
  <tr>
    <td style="padding-right:16px;border-right:2px solid #0f766e">
      <img src="${LOGO}" width="72" height="72" alt="Northfield">
    </td>
    <td style="padding-left:16px">
      <div style="font-size:16px;font-weight:bold;color:#0f172a">Dana Keller</div>
      <div style="color:#0f766e">Business Development, Northfield Design</div>
      <table cellpadding="0" cellspacing="0" style="font-size:12px;margin-top:6px">${row("☎", "+1 555 010 0142", "tel:+15550100142")}${row("✉", "dana@northfield.test", "mailto:dana@northfield.test")}${row("⌂", "www.northfield.test", "https://www.northfield.test")}
      </table>
    </td>
  </tr>
</table>`;

// The seed signs with one plain line, so the browser response carries a designed signature instead.
async function open(page: Page, signature: string) {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  await page.route(/\/v1\/emails(\?.*)?$/, async (route) => {
    if (route.request().method() !== "GET") return route.continue();
    const response = await route.fetch();
    const json = await response.json();
    const data = json.data.map((m: object) => ({ ...m, signature_html: signature, signature_plain: "Dana Keller", signature_sync: true }));
    await route.fulfill({ response, json: { ...json, data } });
  });
  await page.goto("/app/unibox");
  const rows = page.getByRole("button").filter({ has: page.getByLabel("Conversation actions") });
  const thread = rows.filter({ hasText: "Lumina Labs" }).first();
  await expect(thread).toBeVisible({ timeout: 30_000 });
  await thread.click();
  await expect(page.getByLabel("Conversation messages")).toBeVisible();
}

test("a reply and a forward show the signature as it is sent", async ({ page, proof }) => {
  await open(page, SIGNATURE);
  await proof.chapter("Signature", "The composer draws the mailbox's own signature, not its text version");

  await page.keyboard.press("r");
  await page.keyboard.type("Thanks Mira, Thursday afternoon works for us.", { delay: 40 });
  const signature = page.getByRole("region", { name: "Signature" });
  const frame = signature.frameLocator("iframe");
  await expect(frame.getByText("Dana Keller")).toBeVisible();
  await expect(frame.getByRole("img", { name: "Northfield" })).toBeVisible();
  const send = page.getByRole("button", { name: /^Send/ }).first();
  await expect(send).toBeInViewport({ ratio: 1 });
  await proof.dwell();
  await proof.shot("reply-signature", { caption: "A reply with the signature as the recipient gets it" });

  await page.getByRole("button", { name: "Close composer, keeping the draft" }).click();
  await page.keyboard.press("f");
  await expect(page.getByText("Forwarded message")).toBeVisible();
  await expect(frame.getByText("Dana Keller")).toBeVisible();
  await expect(page.getByRole("button", { name: "Send", exact: true })).toBeInViewport({ ratio: 1 });
  await proof.dwell();
  await proof.shot("forward-signature", { caption: "A forward, signed above the message it carries" });

  await page.evaluate(async () => {
    const { useAppStore } = await import(/* @vite-ignore */ "/src/stores/index.ts" as string);
    useAppStore.getState().setTheme("dark");
  });
  await expect(frame.getByText("Dana Keller")).toBeVisible();
  await proof.dwell(500);
  await proof.shot("forward-signature-dark", { caption: "The same forward in the dark theme" });

  await page.setViewportSize({ width: 390, height: 844 });
  await expect(frame.getByText("Dana Keller")).toBeVisible();
  await expect(page.getByRole("button", { name: "Send", exact: true })).toBeInViewport({ ratio: 1 });
  expect(await page.locator("body").evaluate((b) => b.scrollWidth <= b.clientWidth)).toBe(true);
  await proof.dwell(500);
  await proof.shot("forward-signature-phone", { caption: "And on a phone, with Send in reach" });
});
