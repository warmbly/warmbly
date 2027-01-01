import { expect, test } from "../lib/proof.ts";

// Requires ../fixtures/lead-finder.sql applied to this worktree's rich-seed database.
const FIXTURES = process.env.QA_LEAD_FINDER_FIXTURES === "1";

test.skip(!FIXTURES, "Apply qa/fixtures/lead-finder.sql to this stack's database and set QA_LEAD_FINDER_FIXTURES=1.");

test("the Lead finder works from the list in a browser without WebGL2", async ({ page, proof }) => {
  await page.addInitScript(() => {
    const original = HTMLCanvasElement.prototype.getContext;
    HTMLCanvasElement.prototype.getContext = function (this: HTMLCanvasElement, type: string, ...rest: unknown[]) {
      return type.startsWith("webgl") ? null : Reflect.apply(original, this, [type, ...rest]);
    } as typeof original;
  });
  await page.goto("/app/leads");
  await expect(page.getByRole("heading", { name: "Lead finder" })).toBeVisible();
  const notice = page.getByText("This browser cannot show the map");
  await expect(notice).toBeVisible();
  await proof.chapter("Lead finder without WebGL2", "Graphics acceleration is off, so the map cannot draw");

  await expect(page.getByRole("button", { name: "Draw a circle" })).toHaveCount(0);
  await page.getByRole("button", { name: "Dentists", exact: true }).click();
  await expect(page.getByText("Pick a place to search in.")).toBeVisible();
  // A place can come back as a point with no bounds.
  await page.route("**/geocode*", (r) => r.fulfill({ json: { data: [{ label: "Austin, Texas, United States", center: { lat: 30.2672, lng: -97.7431 } }] } }));
  await page.getByRole("textbox", { name: "Location" }).pressSequentially("Austin, Tex", { delay: 60 });
  await page.getByRole("option", { name: /Austin/ }).first().click();
  await expect(page.getByRole("button", { name: "Search this area" })).toBeEnabled();
  await proof.dwell();
  await proof.shot("no-webgl-place", { caption: "Picking a place sets the area to search, with no map to move" });

  await page.getByText("Dentists in downtown Austin").click();
  await expect(page.getByText("Bright Smiles Dental").first()).toBeVisible();
  await proof.dwell();
  await proof.shot("no-webgl-split", { caption: "A short explanation takes the map's place, and the saved search's leads stay in the list" });

  await page.getByRole("button", { name: /^Filters/ }).click();
  const filters = page.getByRole("dialog", { name: "Filters" });
  await expect(filters.getByText("Hide chains and franchises")).toBeVisible();
  await expect(filters.getByText("Only what's in the map view")).toHaveCount(0);
  await page.keyboard.press("Escape");
  await expect(filters).toHaveCount(0);

  await page.getByText("Bright Smiles Dental").first().click();
  const drawer = page.getByRole("complementary", { name: "Lead details" });
  await expect(drawer.getByRole("heading", { name: "Bright Smiles Dental" })).toBeVisible();
  await drawer.getByRole("button", { name: "Close" }).click();
  await expect(drawer).toHaveCount(0);

  await page.getByRole("button", { name: "Map", exact: true }).click();
  await expect(page.getByRole("button", { name: "Show the list" })).toBeVisible();
  await proof.dwell();
  await proof.shot("no-webgl-map", { caption: "In map view the notice offers the list instead" });

  await page.getByRole("button", { name: "Show the list" }).click();
  await expect(notice).toHaveCount(0);
  await expect(page.getByText("Bright Smiles Dental").first()).toBeVisible();
  await proof.dwell();
  await proof.shot("no-webgl-list", { caption: "One click later the leads are back, with nothing in the way" });
});
