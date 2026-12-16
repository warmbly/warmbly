import { expect, test } from "../lib/proof.ts";

test.skip(process.env.QA_WARMUP_VOLUME_FIXTURES !== "1", "Apply qa/fixtures/warmup-volume.sql to this stack's rich-seed database, clear its Redis and set QA_WARMUP_VOLUME_FIXTURES=1.");

test("choose automatic or manual warmup volume for a mailbox", async ({ page, proof }) => {
  // The API contract first, with the dashboard's own credential: the mode is stored, a ramp number
  // changed on its own switches the mailbox to manual, and automatic writes the recommended ramp back.
  const listed = page.waitForResponse((r) => new URL(r.url()).pathname.endsWith("/v1/emails") && r.ok());
  await page.goto("/app/emails");
  const list = await listed;
  const authorization = list.request().headers()["authorization"];
  const rows = await list.json();
  const mailbox = (rows.data ?? rows).find((m: { email: string }) => m.email === "dev.outbound@warmbly.test");
  const patch = (data: Record<string, unknown>) => page.request.patch(`${new URL(list.url()).origin}/v1/emails/${mailbox.id}`, { headers: { authorization }, data });
  const ramp = await (await patch({ warmup_max: 30 })).json();
  expect([ramp.warmup_volume_mode, ramp.warmup_max]).toEqual(["manual", 30]);
  expect((await patch({ warmup_volume_mode: "sometimes" })).status()).toBe(400);
  const reset = await (await patch({ warmup_volume_mode: "auto" })).json();
  expect([reset.warmup_volume_mode, reset.warmup_base, reset.warmup_increase, reset.warmup_max]).toEqual(["auto", 10, 1, 40]);

  await page.goto("/app/emails");
  await page.getByRole("row", { name: /dev\.outbound@warmbly\.test/ }).getByText("dev.outbound@warmbly.test", { exact: true }).click();
  await page.getByRole("button", { name: "Warmup", exact: true }).click();
  const volume = page.getByRole("radiogroup", { name: "Warmup volume" });
  await volume.scrollIntoViewIfNeeded();
  const auto = volume.getByRole("radio", { name: /^Automatic/ });
  const manual = volume.getByRole("radio", { name: /^Manual/ });
  await expect(auto).toHaveAttribute("aria-checked", "true");
  await expect(page.getByText("The ramp below is set by Warmbly. Choose Manual to change it.")).toBeVisible();
  await proof.chapter("Warmup volume", "Automatic by default: Warmbly runs the ramp and leaves campaigns the slots they need");
  await proof.shot("warmup-volume-automatic", { caption: "A mailbox on the recommended ramp reads as Automatic; the ramp numbers are Warmbly's." });

  await manual.click();
  await expect(manual).toHaveAttribute("aria-checked", "true");
  const ceiling = page.getByText("Maximum volume", { exact: true });
  await ceiling.scrollIntoViewIfNeeded();
  await proof.shot("warmup-volume-manual", { caption: "Manual unlocks starting volume, daily increase and maximum, which then apply campaign or not." });

  const saved = () => page.waitForResponse((r) => r.request().method() === "PATCH" && new URL(r.url()).pathname.endsWith(`/v1/emails/${mailbox.id}`));
  let answer = saved();
  await page.getByRole("button", { name: "Save changes", exact: true }).click();
  expect((await (await answer).json()).warmup_volume_mode).toBe("manual");

  await volume.scrollIntoViewIfNeeded();
  await auto.click();
  await expect(auto).toHaveAttribute("aria-checked", "true");
  answer = saved();
  await page.getByRole("button", { name: "Save changes", exact: true }).click();
  expect((await (await answer).json()).warmup_volume_mode).toBe("auto");
  await expect(page.getByText("The ramp below is set by Warmbly. Choose Manual to change it.")).toBeVisible();
});

test("start warmup on several mailboxes with automatic volume", async ({ page, proof }) => {
  await page.goto("/app/emails");
  await page.getByRole("row", { name: /dev\.outbound@warmbly\.test/ }).getByRole("checkbox").click();
  await page.getByRole("row", { name: /dev\.growth@warmbly\.test/ }).getByRole("checkbox").click();
  await page.getByRole("button", { name: "Start warmup", exact: true }).click();
  const dialog = page.getByRole("dialog", { name: "Start warmup" });
  const volume = dialog.getByRole("radiogroup", { name: "Warmup volume" });
  await expect(volume.getByRole("radio", { name: /^Automatic/ })).toHaveAttribute("aria-checked", "true");
  await proof.chapter("Start warmup", "The bulk dialog offers the same choice, Automatic first");
  await proof.shot("bulk-warmup-automatic", { caption: "Automatic sends no ramp numbers, so the selected mailboxes run Warmbly's ramp." });

  await volume.getByRole("radio", { name: /^Manual/ }).click();
  await expect(dialog.getByText("Maximum", { exact: true })).toBeVisible();
  await proof.shot("bulk-warmup-manual", { caption: "Manual shows start, daily increase and maximum for every selected mailbox." });

  const same = dialog.getByRole("switch", { name: "Use the same settings for every mailbox" });
  await same.click();
  await expect(dialog.getByText("Each mailbox starts with the warmup settings it already has.")).toBeVisible();
  await expect(volume).toBeHidden();
  await proof.shot("bulk-warmup-own-settings", { caption: "Switched off, the form folds away and each mailbox keeps its own settings." });
  await dialog.getByRole("button", { name: "Close" }).click();
});
