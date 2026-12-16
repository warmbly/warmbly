import { expect, test } from "../lib/proof.ts";
import { env } from "../lib/env.ts";

// Runs against the store simulator (`GRAPHKIT_API_URL=fake`): any label longer than four characters is
// available, a subdomain of a domain in the order is accepted, and an order reaches ready in seconds.
const REGISTRANT: Record<string, string> = {
  phone: "+1.4155550100",
  address1: "1 Market St",
  city: "San Francisco",
  state: "CA",
  postal_code: "94105",
};

test("add a subdomain with its own mailboxes under a domain in the order, and buy both", async ({ page, proof }) => {
  test.setTimeout(180_000);
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });

  await page.goto("/app/emails/buy");
  await expect(page.getByRole("heading", { name: "Buy mailboxes" })).toBeVisible();
  await page.getByPlaceholder("Your brand, like acme").pressSequentially("tailspin", { delay: 60 });
  const exact = page.getByRole("button", { name: /^Add tailspin\.com for/ });
  await expect(exact).toBeVisible({ timeout: 15_000 });
  await exact.click();

  const order = page.getByRole("region", { name: "Your order" });
  const parent = order.getByRole("article", { name: "tailspin.com" });
  await expect(parent).toBeVisible();
  await proof.chapter("Subdomain", "Any domain in the order can take a subdomain with mailboxes of its own");
  await proof.shot("order-parent", { caption: "A new domain in the order, with Add a subdomain next to its website forward" });

  await parent.getByRole("button", { name: "Add a subdomain" }).click();
  const input = parent.getByLabel("Subdomain with its own mailboxes");
  await input.pressSequentially("www", { delay: 60 });
  await parent.getByRole("button", { name: "Add", exact: true }).click();
  await expect(parent.getByText("www is kept for the website and mail setup. Pick another.")).toBeVisible();
  await proof.dwell();
  await proof.shot("subdomain-refused", { caption: "Names the website or mail setup needs are refused before asking the server" });

  await input.fill("");
  await input.pressSequentially("sales", { delay: 60 });
  await proof.dwell();
  await proof.shot("subdomain-typing", { caption: "Type the part before the dot; the domain is filled in after it" });
  await input.press("Enter");

  const sub = order.getByRole("article", { name: "sales.tailspin.com" });
  await expect(sub).toBeVisible();
  await expect(sub.getByText("Subdomain", { exact: true })).toBeVisible();
  await expect(sub.getByText(/with its records in the DNS of tailspin\.com/)).toBeVisible();
  const summary = page.getByRole("region", { name: "Order summary" });
  await expect(summary.getByText("Subdomain of tailspin.com")).toBeVisible();
  await proof.dwell();
  await proof.shot("order-subdomain", { caption: "sales.tailspin.com gets its own card and mailboxes; the summary charges only its mailboxes" });

  // The registrant is asked for once per workspace: fill whatever this one still lacks.
  const country = page.locator("#registrant-country");
  if ((await country.count()) > 0 && (await country.innerText()).includes("Choose a country")) {
    await country.click();
    await page.getByLabel("Search countries").pressSequentially("United States", { delay: 30 });
    await page.getByLabel("Search countries").press("Enter");
  }
  for (const [key, value] of Object.entries(REGISTRANT)) {
    const field = page.locator(`#registrant-${key}`);
    if ((await field.count()) === 1 && (await field.inputValue()) === "") {
      await field.click();
      await field.pressSequentially(value, { delay: 30 });
    }
  }
  await expect(summary.getByRole("button", { name: /^(Place order|Pay )/ })).not.toHaveAttribute("aria-disabled", "true", { timeout: 20_000 });
  await proof.shot("summary", { caption: "One domain at cost, mailboxes on both, nothing for the subdomain itself" });

  await summary.getByRole("button", { name: /^(Place order|Pay )/ }).click();
  const reauth = page.getByRole("alertdialog", { name: "Confirm it is you" });
  const track = page.getByRole("list", { name: "Setup steps" });
  await expect(reauth.or(track)).toBeVisible({ timeout: 30_000 });
  if (await reauth.isVisible()) {
    await reauth.getByRole("textbox", { name: "Password" }).pressSequentially(env.password, { delay: 40 });
    await reauth.getByRole("button", { name: "Confirm" }).click();
  }
  await expect(track).toBeVisible({ timeout: 30_000 });
  await expect(page.getByText(/mailboxes are ready/)).toBeVisible({ timeout: 120_000 });
  await proof.chapter("Ready", "The domain and its subdomain set up in one order");
  await proof.dwell();
  await proof.shot("setup-done", { caption: "Both set up: mailboxes on tailspin.com and on sales.tailspin.com" });

  await page.goto("/app/emails/domains");
  await page.getByRole("tab", { name: "Purchased" }).or(page.getByRole("button", { name: "Purchased" })).first().click();
  await expect(page.getByText("sales.tailspin.com").first()).toBeVisible({ timeout: 30_000 });
  await page.getByText("sales.tailspin.com").first().click();
  await expect(page.getByText("Subdomain of tailspin.com", { exact: true }).filter({ visible: true }).first()).toBeVisible();
  await proof.chapter("Domains", "The subdomain is listed with the rest, under the domain that holds its records");
  await proof.dwell();
  await proof.shot("subdomain-detail", { caption: "The subdomain's page: its own mailboxes, records kept in tailspin.com's DNS, no renewal" });
});
