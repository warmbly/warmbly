---
name: warmbly-ui-review
description: Review Warmbly changes for user-visible defects before opening any pull request and again before merging or enabling auto-merge. Use for UI bug fixes, changed interactions, shared controls, and backend changes that affect what people see or can do.
---

# Review the user journey

## Establish the scope

1. Identify the actual PR base and head. Check `git status --short`, the full
   `git diff <base>...<head>` and any pending changes intended for the PR.
   At merge time read the current PR revisions and check for intervening
   changes on the target branch that touch the same behavior. Resolve stale or
   unknown revisions before signing off.
2. Name each changed journey by entry point, action and expected visible
   result. Include the issue or screenshot's reproduction steps. Follow shared
   components to their callers and API, worker, permission, default and
   realtime changes to the screens that consume them.
3. If there is no UI impact, record the revisions and the concrete reason and
   finish this review. Other repository checks still apply.

## Trace each affected journey

Use the implementation and existing checks to answer the applicable questions.
Give a concrete observation for each journey. A highlighted control alone
cannot establish that the action worked.

| Area | What to verify |
| --- | --- |
| Reachability | Follow the route, navigation, row and nested actions. Check direct links, back, close, cancel and reopening. Confirm buttons have an effect, disabled states explain why, and a child click cannot also trigger its parent. |
| Data | Trace input through state, query key, serialization, handler, storage and rendered output. Distinguish omitted, empty, zero and false. Check scope, identity and permissions. Historical views must identify the original record and distinguish a preview or unavailable copy from the original. |
| Lists | Compare actual first and last results in both sort directions, tied keys and the next page. Combine filters, remove one, reset all and check empty results. Check local day boundaries, inclusive end dates and reversed ranges. |
| State changes | Follow loading, success, empty, denied, error and retry. Consider rapid changes, stale responses, double submission, optimistic rollback, refresh, realtime arrival and changing workspace or record with a panel open. |
| Layout | Check narrow and short viewports, long values, text zoom, light and dark themes. Trace flex minimums, wrapping, scroll ownership and sticky elements. Keep labels legible and actions reachable by touch without hover. |
| Embedded content | Check the rendered size after scaling on desktop and phone. A long identifier or diagnostic line should wrap without shrinking the surrounding text. For fixed tables, check the last column and bottom edge, zoom controls and keyboard scrolling. Keep the surrounding page within its viewport. |
| Floating controls | Open a child picker inside its real parent. Check portal stacking, clipping, available space, scrolling, hit targets and selection. Check click-away, keyboard order, Enter, Escape one layer at a time, and focus returning to the trigger. |
| Accessibility | Check names, roles, expanded and selected states, focus visibility, error announcements and non-colour cues. Use the shared primitives and conventions in `AGENTS.md`. |

## Reuse the relevant proof

When `AGENTS.md` calls for visual proof, look in `qa/flows/` for the journey
first. Use the smallest matching stack in [the proof playbook](../../../qa/README.md).
These examples show what counts as an observable result.

- `pnpm --dir qa proof unibox-filters` (lite) compares the actual first
  conversation after changing sort and read state. A date chosen in
  **Filters → Custom → From** must change the list and leave Filters usable.
  Also trace the next cursor and new mail arriving in the chosen order.
- `pnpm --dir qa proof unibox-message-size` (lite) checks that long headers
  in a delivery report wrap at normal size. Expand the quoted table and
  check **Actual size** and **Fit to width** after scrolling sideways.
- `pnpm --dir qa proof contact-sent-email` (sandbox) checks the recipient
  and personalized body in **Activity → Email sent**. Also check how the
  send is identified after a template edit, before sync and without mailbox
  access.
- `pnpm --dir qa proof agent-setup` (lite) checks the clipboard before and
  after a client connects and shows the GraphKit approval screen. For OAuth
  changes, trace sign-in return, workspace switching, withheld permissions,
  denial, interrupted setup, token rotation and revocation. Keep recording
  on localhost and stop before an external callback.

## Verify and decide

- Fix defects introduced or exposed in the changed journeys. Recheck the
  original path and affected callers. Update matching guides and API docs.
- Follow the verification rules in `AGENTS.md`. Run the relevant tree's
  typecheck and lint, Go formatting and lint for Go changes, and the docs
  checks for docs changes. Respect the opt-in test policy.
- For changes that warrant visual proof under `AGENTS.md`, follow
  `qa/README.md`. Use a scripted flow on this worktree's seeded localhost
  stack. Show the outcome, including the interaction that was broken. Keep
  shot names stable. Only re-record a follow-up when the visible result
  changed. Record from the main agent, release the stack with `pnpm --dir qa stack down`
  when done and keep media out of git. Browser proof is for reviewers.
  Never drive the UI from screenshots or use customer data.
- Stop before opening or merging if a changed journey still fails, a required
  check fails, or the review cannot establish the expected behavior. State
  the blocker precisely. Distinguish code inspection, commands, recorded
  proof and unverified cases. Do not claim manual verification.
- Recheck base and head just before the action. Repeat this review against
  changed revisions, including after conflict resolution. A merge review
  may reuse evidence for unchanged behavior after checking it still applies.
  This review grants no permission to publish, push or merge.

## Record the result

Include a short **UI review** in the PR description and again in the
pre-merge report. Keep it specific enough for another reviewer to reproduce.

```text
UI review · <opening or merge> · <base SHA> → <head SHA> · <pass, blocked or no UI impact>
<entry point> → <action> → <observable result and how it was verified>
<checks and outcomes, proof if applicable, remaining limitations or reason for no UI impact>
```
