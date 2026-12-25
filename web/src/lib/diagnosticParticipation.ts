import type Inbox from "@/lib/api/models/app/emails/Inbox";

export const MANAGED_RECEIVING_NOTICE = "On Warmbly Cloud, eligible Regular pool mailboxes with receiving enabled can also get plain-text placement tests from other customers. Their mail provider can show your address. Warmbly reports only provider totals.";

export const START_WARMUP_NOTICE = `Authorize automated warmup sends and replies? Starting from Off also enables receiving, including automated reads, spam rescue and flags where supported. ${MANAGED_RECEIVING_NOTICE} Provider policies apply. Warmup cannot guarantee better placement.`;

type Participation = Pick<Inbox, "test_mode" | "test_send_enabled" | "test_receive_enabled">;

export function diagnosticSendingAllowed(row: Participation): boolean {
    return row.test_mode == null || row.test_mode === "legacy" || row.test_mode === "diagnostic" && row.test_send_enabled === true;
}

export function diagnosticWarmupActive(row: Participation & Pick<Inbox, "warmup" | "warmup_paused_at">): boolean {
    return diagnosticSendingAllowed(row) && !!row.warmup && !row.warmup_paused_at;
}
