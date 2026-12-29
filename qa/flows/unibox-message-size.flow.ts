import { expect, test } from "../lib/proof.ts";

test("read a delivery failure with long headers and enlarge a wide table", async ({ page, proof }) => {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  // The rich seed stores a short bounce. Give its saved copy a long diagnostic section for the recording.
  await page.route("**/v1/unibox/dddd1000-0000-0000-0000-000000000007", async (route) => {
    const response = await route.fetch();
    const message = await response.json();
    const body = `
      <h2>Delivery failed</h2>
      <p>${message.body_plain}</p>
      <h3>How to fix it</h3>
      <p>Check that the recipient address is correct before sending again.</p>
      <h3>Diagnostic information</h3>
      <table><tr><td style="white-space:nowrap">Remote server returned 550 5.1.1. The recipient address was rejected.</td></tr></table>
      <pre style="white-space:pre">Original message headers
X-Message-Trace: ${"0123456789ABCDEF".repeat(60)}
End of headers</pre>
      <blockquote type="cite"><table cellpadding="8" border="1"><tr>
        <td style="min-width:180px">Sending server</td>
        <td style="min-width:180px">Receiving server</td>
        <td style="min-width:180px">Delivery status</td>
      </tr></table></blockquote>`;
    await route.fulfill({ response, json: { ...message, body_html: body } });
  });
  await page.goto("/app/unibox/all/dev-thread-omar-bounce");
  const frame = page.getByTitle("Message body", { exact: true });
  const message = frame.contentFrame();
  const heading = message.getByRole("heading", { name: "Delivery failed" });
  const scale = () => frame.evaluate((el) => el.getBoundingClientRect().width / el.clientWidth);
  const fitsPane = () => frame.evaluate((el) => el.clientWidth <= el.parentElement!.clientWidth);
  await expect(heading).toBeVisible({ timeout: 30_000 });
  await expect.poll(scale, { message: "Long headers leave the message at full size" }).toBe(1);
  await expect.poll(fitsPane).toBe(true);
  await proof.chapter("Delivery reports", "Long headers wrap without shrinking the message");
  await proof.shot("delivery-report", { caption: "The bounce and its diagnostic headers at normal size" });

  await page.setViewportSize({ width: 390, height: 844 });
  await expect(heading).toBeInViewport();
  await expect.poll(fitsPane).toBe(true);
  await expect.poll(scale).toBe(1);
  await expect.poll(() => message.locator("body").evaluate((body) => body.scrollWidth <= body.clientWidth)).toBe(true);
  await proof.shot("delivery-report-phone", { caption: "The report wraps in the phone reading pane" });
  await page.getByRole("button", { name: "Show quoted text" }).click();
  const enlarge = page.getByRole("button", { name: "Actual size" });
  const fit = page.getByRole("button", { name: "Fit to width" });
  const region = page.getByRole("region", { name: "Scrollable message" });
  await expect(enlarge).toBeVisible();
  await page.setViewportSize({ width: 320, height: 568 });
  await expect(fit).toBeVisible();
  await expect.poll(scale, { message: "The wide table opens at actual size on the smallest screen" }).toBe(1);
  await page.setViewportSize({ width: 390, height: 844 });
  await expect(enlarge).toBeVisible();
  await expect.poll(scale).toBeLessThan(1);
  await enlarge.click();
  await expect.poll(scale).toBe(1);
  await expect(region).toBeVisible();
  const paneWidth = await region.evaluate((el) => el.clientWidth);
  expect(await message.locator("pre").evaluate((el) => el.scrollWidth)).toBeLessThanOrEqual(paneWidth);
  expect(await region.evaluate((el) => el.scrollWidth)).toBeGreaterThan(paneWidth);
  expect(await page.locator("body").evaluate((body) => body.scrollWidth <= body.clientWidth)).toBe(true);
  await proof.dwell();
  await proof.shot("actual-size", { caption: "Actual size restores the wide message without widening the inbox" });
  await region.press("ArrowRight");
  await expect.poll(() => region.evaluate((el) => el.scrollLeft)).toBeGreaterThan(0);
  const lastColumn = message.getByRole("cell", { name: "Delivery status" });
  await lastColumn.scrollIntoViewIfNeeded();
  await expect(lastColumn).toBeInViewport({ ratio: 0.99 });
  await proof.shot("wide-table", { caption: "The last column stays reachable at actual size" });
  await fit.click();
  await expect.poll(scale).toBeLessThan(1);
  await expect.poll(() => frame.evaluate((el) => el.parentElement!.scrollLeft)).toBe(0);
  await expect(enlarge).toBeVisible();
  await page.getByRole("button", { name: "Hide quoted text" }).click();
  await expect(enlarge).toBeHidden();
  await expect.poll(fitsPane).toBe(true);
  await expect.poll(scale).toBe(1);
});
