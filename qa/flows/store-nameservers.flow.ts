import { expect, test } from "../lib/proof.ts";

// A domain connected before with its owner's own records, and a subdomain whose mailboxes wait on it.
const base = {
  status: "active", provider: null, expires_at: null, auto_renew: false, renew_micros: 0, forwarding_url: null, mail_auth: null, mailbox_count: 0,
  created_at: "2026-12-15T10:00:00Z", source: "connected", renewable: false, forwarding_status: "none", nameservers: [] as string[], parent_domain: null as string | null,
  dns_conflicts: [], owner_verification: null, transfer: null, tracking_host: "",
};
const route53 = { id: "route53", name: "Amazon Route 53", connect: null, help_url: null };
const old = ["ns-1.awsdns-01.com", "ns-2.awsdns-02.net"];
const parentId = "d0000000-0000-4000-8000-000000000001";
const subId = "d0000000-0000-4000-8000-000000000002";
const record = (id: string, type: string, name: string, content: string, managed = false) =>
  ({ id, type, name, content, ttl: 3600, priority: type === "MX" ? 1 : null, managed, purpose: managed ? "mx" : "imported" });

test("a waiting subdomain asks for its domain's nameservers", async ({ page, proof }) => {
  test.setTimeout(120_000);
  let moved = false;
  const parent = () => ({
    ...base, id: parentId, name: "northfield.com", nameservers: moved ? ["darwin.ns.example.com", "uma.ns.example.com"] : [],
    connection: moved
      ? { method: "nameservers", status: "pending", expires_at: new Date(Date.now() + 47.8 * 3600_000).toISOString(), checked_at: null, current_nameservers: old, dns_provider: route53, records_check: null }
      : { method: "manual", status: "active", expires_at: null, checked_at: new Date().toISOString(), current_nameservers: old, dns_provider: route53, records_check: { status: "ok", missing: 0, checked_at: new Date().toISOString() } },
    dns: [record("r1", "A", "@", "192.0.2.10"), record("r2", "MX", "@", "smtp.google.com"), record("r3", "CNAME", "www", "site.example.net")],
  });
  const sub = () => ({
    ...base, id: subId, name: "mail.northfield.com", provider: "google", mailbox_count: 3, parent_domain: "northfield.com",
    connection: { method: "subdomain", status: "active", expires_at: null, checked_at: null, current_nameservers: old, dns_provider: route53,
      records_check: moved ? null : { status: "missing", missing: 4, checked_at: new Date().toISOString() } },
    dns: [record("s1", "MX", "@", "smtp.google.com", true)],
  });
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  await page.route(/\/v1\/store\/domains(\?.*)?$/, (route) => route.fulfill({ json: { data: [parent(), sub()], pagination: { has_more: false, next_cursor: null } } }));
  await page.route(`**/v1/store/domains/${parentId}`, (route) => route.fulfill({ json: parent() }));
  await page.route(`**/v1/store/domains/${subId}`, (route) => route.fulfill({ json: sub() }));
  await page.route(`**/v1/store/domains/${parentId}/connection`, (route) => {
    moved = true;
    return route.fulfill({ json: parent() });
  });

  await page.goto(`/app/emails/domains?tab=purchased&store_domain=${subId}`);
  const drawer = page.getByRole("dialog", { name: "mail.northfield.com" });
  await expect(drawer.getByText("Change nameservers to finish")).toBeVisible({ timeout: 20_000 });
  await expect(drawer.getByText("DNS records", { exact: true })).toHaveCount(0);
  await proof.chapter("Waiting", "A subdomain's mailboxes wait for its domain's nameservers, and nothing is typed in by hand");
  await proof.dwell();
  await proof.shot("waiting-subdomain", { caption: "The waiting subdomain: one button changes the nameservers of the domain above it" });

  await drawer.getByRole("button", { name: "Change nameservers" }).click();
  await page.getByRole("button", { name: "Use nameservers" }).click();
  await expect(drawer.getByText("darwin.ns.example.com")).toBeVisible();
  await proof.chapter("Nameservers", "The two nameservers to set at the registrar, after checking the copied records");
  await proof.dwell();
  await proof.shot("nameserver-steps", { caption: "The steps that follow: check the copied records, then set the two nameservers" });
  await page.keyboard.press("Escape");

  await page.goto(`/app/emails/domains?tab=purchased&store_domain=${parentId}`);
  const own = page.getByRole("dialog", { name: "northfield.com", exact: true });
  await expect(own.getByText("DNS records", { exact: true })).toBeVisible({ timeout: 20_000 });
  await own.getByText("DNS records", { exact: true }).scrollIntoViewIfNeeded();
  await expect(own.getByText("192.0.2.10")).toBeVisible();
  await proof.dwell();
  await proof.shot("copied-records", { caption: "The copied records on the domain's page, to check before the switch" });
});
