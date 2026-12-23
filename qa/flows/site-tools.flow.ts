import type { Page } from "@playwright/test";
import { expect, test } from "../lib/proof.ts";

// Fixed answers in place of public DNS, so the recording never leaves localhost.
const zone: Record<string, string[]> = {
  "TXT acme-outreach.com": ["v=spf1 include:_spf.google.com include:spf.old-newsletter.com ~all"],
  "TXT _spf.google.com": ["v=spf1 ip4:74.125.0.0/16 ip4:209.85.128.0/17 ~all"],
  "TXT google._domainkey.acme-outreach.com": ["v=DKIM1; k=rsa; p="],
  "TXT _dmarc.acme-outreach.com": ["v=DMARC1; p=none; rua=mailto:dmarc@acme-outreach.com"],
  "MX acme-outreach.com": ["1 aspmx.l.google.com.", "5 alt1.aspmx.l.google.com."],
  "A aspmx.l.google.com": ["192.0.2.1"],
  "A alt1.aspmx.l.google.com": ["192.0.2.2"],
};
const types: Record<string, number> = { A: 1, MX: 15, TXT: 16, AAAA: 28 };

// A still taller than the window would otherwise carry the sticky header across its middle.
const unpinHeader = (page: Page) => page.locator("#site-header").evaluate((node) => (node.style.position = "static"));

async function fakeDns(page: Page) {
  await page.route("https://cloudflare-dns.com/**", (route) => {
    const query = new URL(route.request().url()).searchParams;
    const type = query.get("type")!;
    const data = zone[`${type} ${query.get("name")}`] ?? [];
    return route.fulfill({
      headers: { "access-control-allow-origin": "*", "content-type": "application/dns-json" },
      json: { Status: 0, Answer: data.map((d) => ({ type: types[type], data: type === "TXT" ? `"${d}"` : d })) },
    });
  });
}

const headers = `Delivered-To: sam@example.org
Received: by 2002:a05:6402:1 with SMTP id x; Mon, 21 Dec 2026 09:00:40 -0800 (PST)
Received: from mail-a.google.com by mx.google.com with SMTPS id y; Mon, 21 Dec 2026 09:00:39 -0800 (PST)
Received: from [192.0.2.7] by smtp.gmail.com with ESMTPSA id z; Mon, 21 Dec 2026 17:00:30 +0000
Authentication-Results: mx.google.com;
 dkim=pass header.i=@mailer.example.net header.s=s1;
 spf=pass smtp.mailfrom=bounce@mailer.example.net;
 dmarc=fail (p=NONE) header.from=acme-outreach.com
DKIM-Signature: v=1; a=rsa-sha256; d=mailer.example.net; s=s1; bh=x; b=y
From: Jo <jo@acme-outreach.com>
Subject: Question about your hiring
Message-ID: <1@acme-outreach.com>`;

test.describe("marketing site free tools", () => {
  test.skip(process.env.QA_SITE !== "1", "Run against this worktree’s local marketing site with QA_SITE=1.");
  test.use({ signedIn: false });

  test("Check a domain, a draft and a message", async ({ page, proof }) => {
    await fakeDns(page);
    await page.goto("/deliverability/");
    const footer = page.getByRole("contentinfo");
    await footer.scrollIntoViewIfNeeded();
    for (const name of ["SPF checker", "Email spam checker", "Terms", "Privacy"]) await expect(footer.getByRole("link", { name })).toBeVisible();
    await proof.dwell();
    await proof.shot("site-tools-footer", { caption: "Every tool in the footer, with Terms and Privacy now under Company", target: footer });
    await page.evaluate(() => scrollTo(0, 0));
    await page.getByRole("banner").getByRole("link", { name: "Product" }).first().hover();
    const entry = page.getByRole("banner").getByRole("link", { name: /^Free tools/ }).first();
    await expect(entry).toBeVisible();
    await proof.dwell();
    await proof.shot("site-tools-menu", { caption: "Free tools in the Product menu" });
    await entry.click();
    await expect(page).toHaveURL(/\/tools\/(\?|$)/);
    await expect(page.getByRole("heading", { level: 1 })).toContainText("Free tools");
    await proof.dwell();
    await proof.shot("site-tools-hub", { caption: "The free tools hub" });

    await page.getByRole("link", { name: /^Email domain checker SPF/ }).click();
    const tool = page.locator("#tool");
    await tool.getByLabel("Domain").fill("not a domain");
    await tool.getByRole("button", { name: "Check" }).click();
    await expect(tool.getByRole("alert")).toContainText("Enter a domain");
    await tool.getByLabel("Domain").fill("https://www.acme-outreach.com/pricing");
    await tool.getByRole("button", { name: "Check" }).click();
    await expect(tool.getByRole("status")).toContainText("1 record to fix");
    await tool.getByText("All SPF findings").click();
    await unpinHeader(page);
    await expect(tool.getByText("An include does not resolve").last()).toBeVisible();
    await proof.dwell();
    await proof.shot("site-tools-domain", { caption: "One domain checked: a dead SPF include, a revoked DKIM key and a monitor-only DMARC policy", target: tool });

    await page.goto("/tools/dkim-checker/");
    await tool.getByLabel("Domain").fill("acme-outreach.com");
    await tool.getByLabel(/Selector/).fill("missing");
    await tool.getByRole("button", { name: "Check" }).click();
    await expect(tool.getByRole("status")).toContainText("DKIM needs fixing");
    await proof.dwell();
    await proof.shot("site-tools-dkim", { caption: "A selector with no key says how to find the right one", target: tool });

    await page.goto("/tools/spam-checker/");
    await tool.getByRole("button", { name: /example with problems/ }).click();
    await expect(tool.getByRole("status")).toContainText("Reword this");
    await proof.dwell();
    await proof.shot("site-tools-spam", { caption: "A draft scored, with each trigger word on its line", target: tool });
    await tool.getByLabel("Subject line").fill("Question about your hiring");
    await tool.getByLabel("Email", { exact: true }).fill("Hi Sam,\n\nSaw you are hiring two SDRs. Who looks after their mailboxes today?\n\nJo");
    await expect(tool.getByRole("status")).toContainText("100");
    await page.getByRole("heading", { name: "Spam trigger words we look for" }).scrollIntoViewIfNeeded();
    await expect(page.getByText("act now").first()).toBeVisible();
    await proof.dwell();
    await proof.shot("site-tools-spam-words", { caption: "Every tool page explains itself; this one lists the words it looks for" });

    await page.goto("/tools/subject-line-tester/");
    await tool.getByLabel("Subject line").fill("Re: Unlock 3x more pipeline before this quarter ends!!");
    await tool.getByLabel(/First line/).fill("Hi Sam, saw you are hiring two SDRs");
    await expect(tool.getByRole("status")).toContainText("2 things to change");
    await proof.dwell();
    await proof.shot("site-tools-subject", { caption: "A subject previewed on a computer and a phone", target: tool });

    await page.goto("/tools/email-header-analyzer/");
    await tool.getByLabel("Email headers").fill(headers);
    await tool.getByRole("button", { name: "Analyze headers" }).click();
    await expect(tool.getByRole("status")).toContainText("Something failed");
    await expect(tool.getByText("DKIM: pass, signed by another domain")).toBeVisible();
    await unpinHeader(page);
    await proof.dwell();
    await proof.shot("site-tools-headers", { caption: "SPF and DKIM pass for another domain, so DMARC fails", target: tool });
  });

  test("Build records and plan mailboxes", async ({ page, proof }) => {
    await page.goto("/tools/spf-generator/");
    const tool = page.locator("#tool");
    await tool.getByLabel("Google Workspace").check();
    await tool.getByLabel(/own mail servers/).fill("203.0.113.0/24 nonsense");
    await expect(tool.locator("[data-value]")).toHaveText("v=spf1 ip4:203.0.113.0/24 include:_spf.google.com ~all");
    await expect(tool.getByRole("alert")).toContainText("nonsense");
    await proof.dwell();
    await proof.shot("site-tools-spf-generator", { caption: "An SPF record built live, with an invalid entry named", target: tool });

    await page.goto("/tools/dmarc-generator/");
    await tool.getByRole("textbox", { name: "Your domain" }).fill("acme-outreach.com");
    await tool.getByLabel(/reports go/).fill("reports@example-dmarc.net");
    await expect(tool.locator("[data-value]")).toHaveText("v=DMARC1; p=none; rua=mailto:reports@example-dmarc.net");
    await expect(tool.locator("[data-notes]")).toContainText("acme-outreach.com._report._dmarc");
    await proof.dwell();
    await proof.shot("site-tools-dmarc-generator", { caption: "A DMARC record, with the extra record an outside report address needs", target: tool });

    await page.goto("/tools/mailbox-calculator/");
    await tool.getByLabel("New contacts per month").fill("7000");
    await tool.getByLabel(/Cold emails per mailbox/).fill("50");
    await expect(tool.locator('[data-out="mailboxes"]')).toHaveText("25");
    await expect(tool.locator('[data-out="domains"]')).toHaveText("9");
    await proof.dwell();
    await proof.shot("site-tools-calculator", { caption: "1,000 emails a day needs 25 mailboxes on 9 domains", target: tool, ignore: [tool.locator("[data-ready]")] });

    await page.goto("/tools/email-permutator/");
    await tool.getByLabel("First name").fill("Zoë");
    await tool.getByLabel("Last name").fill("O’Brien");
    await tool.getByLabel("Company domain").fill("acme-outreach.com");
    await expect(tool.getByRole("status")).toContainText("18 possible addresses");
    await expect(tool.getByText("zoe.obrien@acme-outreach.com", { exact: true })).toBeVisible();
    await proof.dwell();
    await proof.shot("site-tools-permutator", { caption: "Likely addresses, with a warning to verify them first", target: tool });
  });

  test("Tools on a phone", async ({ page, proof }) => {
    await fakeDns(page);
    await page.goto("/tools/");
    await proof.dwell();
    await page.setViewportSize({ width: 375, height: 812 });
    for (const slug of ["", "domain-checker/", "spf-checker/", "dkim-checker/", "dmarc-checker/", "mx-lookup/", "spf-generator/", "dmarc-generator/", "spam-checker/", "subject-line-tester/", "email-header-analyzer/", "mailbox-calculator/", "email-permutator/"]) {
      await page.goto(`/tools/${slug}`);
      expect(await page.evaluate(() => document.documentElement.scrollWidth), `${slug} scrolls sideways`).toBeLessThanOrEqual(375);
    }
    await page.goto("/tools/spf-checker/");
    const tool = page.locator("#tool");
    await tool.getByLabel("Domain").fill("acme-outreach.com");
    await tool.getByRole("button", { name: "Check" }).click();
    await expect(tool.getByRole("status")).toContainText("SPF needs fixing");
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(375);
    await tool.scrollIntoViewIfNeeded();
    await proof.dwell();
    await proof.shot("site-tools-phone", { caption: "The SPF checker on a phone", target: tool });
  });
});
