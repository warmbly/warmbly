import { expect, test } from "../lib/proof.ts";

test("search contacts and open a contact's details", async ({ page, proof }) => {
  await page.goto("/app/contacts");
  await expect(page.getByRole("table")).toBeVisible();
  await proof.chapter("Contacts", "Search the list, then open one contact");

  await page.getByRole("textbox", { name: /Search by name/ }).pressSequentially("beth", { delay: 60 });
  const row = page.getByRole("row", { name: /Beth Chen/ });
  await expect(row).toBeVisible();
  await expect(page.getByRole("row", { name: /Carlos Diaz/ })).toBeHidden();
  await proof.shot("search-results", { caption: "Search narrowed to one contact" });

  await row.click();
  await expect(page.getByText("beth.chen@initech.test").last()).toBeVisible();
  await proof.dwell();
  // "Checked ... 4m ago" drifts between runs; ignored so it never reads as a change.
  await proof.shot("contact-details", { caption: "Contact details drawer", ignore: [page.getByText(/\d+[smhd] ago/)] });
});

test("exclude custom field values while filtering contacts", async ({ page, proof }) => {
  await page.route("**/v1/auth/me", async (route) => {
    const response = await route.fetch();
    await route.fulfill({ response, json: { ...await response.json(), product_tour_completed_at: "2026-01-01T00:00:00Z" } });
  });
  const button = (name: string) => page.getByRole("button", { name, exact: true });
  const count = (n: number) => page.getByText(`${n} contacts`, { exact: true }).first();
  const value = page.getByRole("textbox", { name: "Value", exact: true });
  const salesLead = page.getByRole("row", { name: /Isla Kerr.*Sales Lead/ });
  await page.goto("/app/contacts");
  await expect(count(30)).toBeVisible();
  await button("Choose columns").click();
  const titleShown = await page.getByRole("button", { name: /Move title:/ }).isVisible();
  if (!titleShown) await page.getByRole("button", { name: /^title\s*custom$/i }).click();
  await page.keyboard.press("Escape");
  await expect(salesLead).toBeVisible();
  await proof.chapter("Custom fields", "Exclude a word anywhere in a job title or match the whole title");

  await button("Add filter").click();
  await page.getByRole("menuitem", { name: "Custom field" }).click();
  await page.getByRole("menuitem", { name: "title", exact: true }).click();
  await expect(value).toBeFocused();
  await page.getByText("Does not contain", { exact: true }).click();
  await expect(page.getByRole("radio", { name: "Does not contain" })).toBeChecked();
  await expect(value).toBeInViewport();
  await value.pressSequentially("Sales", { delay: 70 });
  await expect(count(24)).toBeVisible();
  await expect(salesLead).toBeHidden();
  await expect(page.getByRole("row", { name: /Beth Chen/ })).toBeVisible();
  await expect(page.getByText("24 matches", { exact: true })).toBeVisible();
  await proof.shot("custom-field-exclusion", { caption: "Six job titles contain Sales. Contacts with no title stay in the list." });

  await value.press("Enter");
  await expect(value).toBeHidden();
  const pill = page.getByRole("button", { name: /title.*does not contain.*Sales/ });
  await expect(pill).toBeFocused();
  await expect(count(24)).toBeVisible();
  await proof.shot("custom-field-closed", { caption: "The active filter remains readable with the editor closed." });

  await pill.click();
  await expect(value).toHaveValue("Sales");
  await page.getByText("Is not", { exact: true }).click();
  await expect(count(30)).toBeVisible();
  await expect(salesLead).toBeVisible();
  await value.fill("VP Sales");
  await expect(count(28)).toBeVisible();
  await expect(page.getByRole("row", { name: /Ava Lindqvist/ })).toBeHidden();
  await expect(salesLead).toBeVisible();
  await expect(page.getByText("28 matches", { exact: true })).toBeVisible();
  await proof.shot("custom-field-exact", { caption: "Is not excludes the two VP Sales contacts and keeps Sales Lead." });
  await button("Done").click();
  await button("Remove title filter").click();
  await expect(count(30)).toBeVisible();
  await expect(page.getByRole("row", { name: /Ava Lindqvist/ })).toBeVisible();
  await proof.dwell();
  if (!titleShown) {
    await button("Choose columns").click();
    await page.getByRole("button", { name: /^title\s*custom$/i }).click();
    await page.keyboard.press("Escape");
  }
});
