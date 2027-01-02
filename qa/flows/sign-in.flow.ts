import type { Page } from "@playwright/test";
import { env } from "../lib/env.ts";
import { expect, test } from "../lib/proof.ts";

// The local stack has no Google or Apple client, so the list of ways in is stubbed onto the real config.
async function offerProviders(page: Page) {
  await page.route("**/v1/auth/config", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), providers: ["google", "apple"] } });
  });
}

test.use({ signedIn: false });

test("sign in with an emailed link, and the tab that asked follows", async ({ page, context, proof }) => {
  await offerProviders(page);
  await page.goto("/auth/login");
  await expect(page.getByRole("button", { name: "Continue with email" })).toBeVisible();
  await proof.chapter("Sign in", "Every way in as one list, with the one used last on top");
  await proof.dwell();
  await proof.shot("sign-in-options", { caption: "The new sign-in page: one list of ways in, a moving picture beside it" });

  await page.getByRole("button", { name: "Continue with email" }).click();
  await page.getByPlaceholder("name@company.com").pressSequentially(env.email, { delay: 30 });
  await proof.shot("email-form", { caption: "Email first; the password is one click away" });
  await page.getByRole("button", { name: "Continue", exact: true }).click();
  await expect(page.getByRole("heading", { name: "Check your email" })).toBeVisible();
  await proof.dwell();
  await proof.shot("check-your-email", { caption: "One email with a link and a code; a development stack also shows both here, so no mail server is needed" });

  const [linkTab] = await Promise.all([context.waitForEvent("page"), page.getByRole("link", { name: "Open the link" }).click()]);
  await expect(linkTab).toHaveURL(/\/app\/emails/, { timeout: 20_000 });
  await expect(page).toHaveURL(/\/app\/emails/, { timeout: 20_000 });
  await proof.dwell();
  await linkTab.close();
});

test("open an account with just an email", async ({ page, proof }) => {
  await page.goto("/auth/login");
  await page.getByRole("button", { name: "Create an account" }).click();
  await expect(page.getByRole("heading", { name: "Create your account" })).toBeVisible();
  await proof.chapter("New account", "An address and its code; a password is optional");
  await page.getByPlaceholder("name@company.com").pressSequentially(`robin.${Date.now()}@acme.test`, { delay: 20 });
  await proof.shot("sign-up", { caption: "Signing up starts with an email address" });
  await page.getByRole("button", { name: "Continue", exact: true }).click();
  await page.getByRole("button", { name: /^Use \d{6}$/ }).click();
  await expect(page).toHaveURL(/\/onboarding/, { timeout: 20_000 });
  await expect(page.getByPlaceholder("John")).toBeVisible();
  await proof.dwell();
  await proof.shot("onboarding-name", { caption: "The first step asks for the name, in the same layout" });
});

test("password and authenticator, wrong codes and an address with no account", async ({ page, proof }) => {
  await page.goto("/auth/login");
  await page.getByPlaceholder("name@company.com").fill("nobody@acme.test");
  await page.getByRole("button", { name: "Continue", exact: true }).click();
  await proof.chapter("When something is off", "Refusals are written under the field they belong to");
  await page.getByRole("textbox", { name: "Verification code" }).pressSequentially("000000", { delay: 60 });
  await expect(page.getByRole("alert")).toBeVisible();
  await proof.dwell();
  await proof.shot("wrong-code", { caption: "A wrong code clears the boxes and says why" });
  await page.getByRole("button", { name: /^Use \d{6}$/ }).click();
  await expect(page.getByRole("heading", { name: "No account yet" })).toBeVisible();
  await proof.dwell();
  await proof.shot("no-account", { caption: "An address with no account is asked before one is opened" });

  // The seeded account has no authenticator, so the password's answer is stubbed.
  await page.route("**/v1/auth/login", (route) => route.fulfill({ json: { code_required: false, two_fa_required: true, pending_token: "proof", expires_in: 300 } }));
  await page.getByRole("button", { name: "Use another email" }).click();
  await page.getByRole("button", { name: "Use a password" }).click();
  await page.getByPlaceholder("name@company.com").fill(env.email);
  await page.getByPlaceholder("Enter your password").fill(env.password);
  await proof.shot("password-form", { caption: "Email and password on one screen" });
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
  await expect(page.getByRole("heading", { name: "One more check" })).toBeVisible();
  await proof.dwell();
  await proof.shot("authenticator", { caption: "With an authenticator, its code is the only one asked for" });

  await page.goto("/auth/reset-password");
  await expect(page.getByRole("heading", { name: "Reset your password" })).toBeVisible();
  await proof.shot("reset-password", { caption: "Resetting a password uses the same layout" });
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto("/auth/login");
  await expect(page.getByPlaceholder("name@company.com")).toBeVisible();
  await proof.dwell(500);
  await proof.shot("sign-in-phone", { caption: "On a phone the form has the screen to itself" });
});

test("an agency's clients sign in under the agency's own brand", async ({ page, proof }) => {
  // The seed has no verified portal domain, so the lookup is stubbed.
  await page.route("**/v1/auth/portal?**", (route) => route.fulfill({ json: {
    portal: true,
    sign_in: "warmbly",
    host: "app.northwind.example",
    main_url: env.webURL,
    captcha_frame: false,
    agency_id: "11111111-1111-4111-8111-111111111111",
    brand: { name: "Northwind Growth", accent_color: "#0f766e" },
  } }));
  await page.goto("/auth/login?portal=app.northwind.example");
  await expect(page.getByRole("heading", { name: "Sign in to Northwind Growth" })).toBeVisible();
  await proof.chapter("Agency portals", "The agency's page and colour stay; the steps inside are the new ones");
  await proof.shot("portal-sign-in", { caption: "An agency portal keeps its own page, name and colour" });
  await page.getByPlaceholder("name@company.com").fill(env.email);
  await page.getByRole("button", { name: "Continue", exact: true }).click();
  await expect(page.getByRole("heading", { name: "Check your email" })).toBeVisible();
  await proof.dwell();
  await proof.shot("portal-code", { caption: "The code step inside an agency's page" });
});

test("the sign-in email", async ({ page, request, proof }) => {
  const address = `alex.${Date.now()}@acme.test`;
  await page.goto("/auth/login");
  await page.getByPlaceholder("name@company.com").fill(address);
  await page.getByRole("button", { name: "Continue", exact: true }).click();
  await expect(page.getByRole("heading", { name: "Check your email" })).toBeVisible();

  let id = "";
  await expect.poll(async () => {
    const res = await request.get(`${env.mailpitURL}/api/v1/search?query=${encodeURIComponent(`to:"${address}"`)}&limit=1`);
    id = (await res.json()).messages[0]?.ID ?? "";
    return id;
  }, { timeout: 20_000 }).not.toBe("");

  await page.goto(`${env.mailpitURL}/view/${id}.html`);
  await expect(page.getByRole("heading", { name: "Sign in to Warmbly" })).toBeVisible();
  await page.waitForLoadState("networkidle");
  await proof.chapter("The email", "One code, one button, in light and dark mail apps");
  await proof.shot("email-light", { caption: "The code email: the code in a box, one button, and the sign-in page's sky" });
  await page.emulateMedia({ colorScheme: "dark" });
  await proof.dwell();
  await proof.shot("email-dark", { caption: "The same email in a mail app's dark mode" });
});

// The Full access preset in docs/content/docs/api/permissions.mdx.
const FULL_ACCESS = 546601697279;

test("an AI agent asks for access", async ({ page, request, proof }) => {
  const res = await request.post(`${env.apiURL}/v1/auth/cli/code`, { data: { client_name: "AI agent", hostname: "workbench", scopes: FULL_ACCESS } });
  expect(res.status()).toBe(201);
  const start = await res.json();

  await page.goto(start.verification_uri_complete);
  await expect(page.getByPlaceholder("name@company.com")).toBeVisible();
  await proof.chapter("From an agent", "Open the link it gives you and approve");
  await page.getByPlaceholder("name@company.com").pressSequentially(env.email, { delay: 20 });
  await page.getByRole("button", { name: "Continue", exact: true }).click();
  await page.getByRole("button", { name: /^Use \d{6}$/ }).click();
  await expect(page.getByRole("heading", { name: /wants access to/ })).toBeVisible({ timeout: 20_000 });
  await proof.dwell();
  await proof.shot("agent-approval", { caption: "Someone opens the link and sees what the agent asked for, here full access" });
  await page.setViewportSize({ width: 390, height: 844 });
  await expect(page.getByRole("button", { name: "Authorize", exact: true })).toBeVisible();
  await proof.shot("agent-approval-phone", { caption: "The same request on a phone" });
  await page.setViewportSize({ width: 1920, height: 1080 });
  await page.getByRole("button", { name: "Authorize", exact: true }).click();
  await expect(page.getByRole("heading", { name: "AI agent is connected" })).toBeVisible();
  await proof.shot("agent-approved", { caption: "Approved: the agent picks its key up by itself" });
});

// A self-host is invite only after its first account: run with DISABLE_REGISTRATION=false.
test("someone with no account opens an agent's link", async ({ page, request, proof }) => {
  const res = await request.post(`${env.apiURL}/v1/auth/cli/code`, { data: { client_name: "AI agent", hostname: "workbench", scopes: FULL_ACCESS } });
  const start = await res.json();
  await page.goto(start.verification_uri_complete);
  await expect(page.getByPlaceholder("name@company.com")).toBeVisible();
  await proof.chapter("No account yet", "The same link opens one and comes back to the request");
  await page.getByPlaceholder("name@company.com").pressSequentially(`sam.${Date.now()}@acme.test`, { delay: 20 });
  await page.getByRole("button", { name: "Continue", exact: true }).click();
  await page.getByRole("button", { name: /^Use \d{6}$/ }).click();
  await page.getByRole("button", { name: /^Create/ }).click();
  await expect(page.getByRole("heading", { name: /wants access to/ })).toBeVisible({ timeout: 20_000 });
  await proof.dwell();
  await proof.shot("agent-new-account", { caption: "A new account lands on the agent's request, not on setup" });
  await page.getByRole("button", { name: "Authorize", exact: true }).click();
  await expect(page.getByRole("heading", { name: "AI agent is connected" })).toBeVisible();
  const key = await (await request.post(`${env.apiURL}/v1/auth/cli/poll`, { data: { device_code: start.device_code } })).json();
  expect(key.token).toMatch(/^wmbly_/);
});
