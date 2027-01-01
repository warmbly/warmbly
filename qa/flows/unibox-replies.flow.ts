import { expect, test } from "../lib/proof.ts";

test.skip(process.env.QA_UNIBOX_DRAFTS_FIXTURES !== "1", "Apply the Unibox Drafts fixture to the local rich seed.");

test("choose which replies the agent drafts and which labels clear", async ({ page, proof }) => {
  await page.goto("/app/settings/workspace");
  const language = page.getByRole("button", { name: "AI writing language" });
  const agent = page.getByRole("switch", { name: "Draft replies for me" });
  const other = page.getByRole("switch", { name: "Include other conversations we started" });
  const label = page.getByRole("checkbox", { name: "Lead", exact: true });
  await expect(language).toBeEnabled();
  await proof.chapter("Workspace settings", "Choose a writing language and which conversations get drafts");
  if (!(await language.innerText()).includes("French")) {
    await language.click();
    await page.getByText("French", { exact: true }).click();
    await expect(language).toBeEnabled();
  }
  if (!(await agent.isChecked())) await agent.click();
  await expect(other).toBeEnabled();
  if (!(await other.isChecked())) await other.click();
  await expect(other).toBeEnabled();
  await expect(label).toBeVisible();
  if (!(await label.isChecked())) {
    const saved = page.waitForResponse((response) =>
      response.url().includes("/v1/categories/") && response.request().method() === "PATCH");
    await label.click();
    expect((await saved).ok()).toBe(true);
  }
  await expect(label).toBeChecked();
  await expect(label).toBeEnabled();
  await page.reload();
  await expect(language).toContainText("French");
  await expect(other).toBeChecked();
  await expect(label).toBeChecked();
  await other.scrollIntoViewIfNeeded();
  await proof.shot("workspace-drafts", { caption: "Drafts for replies after a manual follow-up and task labels that clear on reply or archive" });
});

test("focus on unanswered conversations and review an AI reply without sending", async ({ page, proof }) => {
  await page.goto("/app/settings/profile");
  const shortcut = page.getByRole("switch", { name: /Draft an empty reply with/ });
  await expect(shortcut).toBeEnabled();
  if (!(await shortcut.isChecked())) {
    const saved = page.waitForResponse((response) =>
      response.url().endsWith("/v1/auth/me/send-preferences") && response.request().method() === "PUT");
    await shortcut.click();
    expect((await saved).ok()).toBe(true);
  }
  await page.goto("/app/unibox");
  const rows = page.getByRole("button").filter({ has: page.getByLabel("Conversation actions") });
  const answered = rows.filter({ hasText: "Cinderworks" });
  const waiting = rows.filter({ hasText: "Lumina Labs" });
  const filter = page.getByRole("checkbox", { name: "Hide threads where we sent the last message" });
  await expect(answered).toBeVisible();
  await proof.chapter("Waiting on me", "Hide the answered Cinderworks thread and open the latest reply from Mira");
  await filter.check();
  await expect(answered).toHaveCount(0);
  await expect(waiting).toBeVisible();
  await proof.shot("unanswered", { caption: "Cinderworks drops out while the contact's latest reply at Lumina Labs stays visible" });
  await waiting.click();
  const draft = page.getByRole("textbox", { name: "AI reply draft" });
  await expect(draft).toHaveValue(/Hi Mira/);
  const original = await draft.inputValue();
  const outline = [
    "Bonjour Mira,", "", "Nous pouvons conserver le tarif proposé jusqu’à la fin du mois.",
    "", "Voici ce que je vous propose pour la suite.", "", "Lundi", "Nous passons en revue les résultats.",
    "", "Mercredi", "Nous présentons le rapport à votre équipe.", "", "Vendredi", "Nous faisons le point ensemble.",
    "", "Quel créneau vous conviendrait le mieux ?", "", "À bientôt,",
  ].join("\n");
  await draft.fill(outline);
  await expect.poll(() => draft.evaluate((el) => el.clientHeight)).toBeGreaterThan(200);
  await proof.shot("growing-draft", { caption: "The agent draft expands while the conversation and approval controls stay visible" });
  await draft.fill(original);
  await page.getByRole("button", { name: "Reply", exact: true }).last().click();
  const reply = page.getByRole("textbox", { name: "Reply", exact: true });
  await expect(reply).toHaveValue("");
  // Only the generated text is simulated. The shortcut and editor run against the saved profile.
  await page.route("**/v1/unibox/reply/draft", (route) =>
    route.fulfill({ json: { text: outline, charged_usd: 0, tokens_used: 0, balance_usd: 0, model: "fixture" } }));
  await proof.chapter("Draft with Ctrl+J", "A blank reply starts a draft. With text, the same shortcut opens the menu.");
  await reply.press("Control+j");
  await expect(reply).toHaveValue(outline);
  await expect(page.getByRole("button", { name: "Keep", exact: true })).toBeVisible();
  await expect.poll(() => reply.evaluate((el) => el.clientHeight)).toBeGreaterThan(288);
  await expect(page.getByRole("region", { name: "Conversation messages" })).toBeInViewport();
  await expect(page.getByRole("button", { name: "Send", exact: true })).toBeInViewport();
  await proof.shot("reply-review", { caption: "Ctrl+J fills a blank reply with sample text for review and leaves Send in reach" });
  await page.getByRole("button", { name: "Keep", exact: true }).click();
  await reply.press("Control+j");
  await expect(page.getByRole("button", { name: /Continue writing/ })).toBeEnabled();
  await proof.shot("reply-menu", { caption: "With text in the editor, Ctrl+J opens the writing menu" });
});
