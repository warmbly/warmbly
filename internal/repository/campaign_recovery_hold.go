package repository

const campaignRecoveryReason = "Waiting for send confirmation. Warmbly will continue this contact automatically when the outcome is confirmed."

// reviewPendingSQL is a lead in a review campaign that nobody has approved yet.
// Like the recovery hold it is its own column, so no other hold's write lifts it.
func reviewPendingSQL(alias string) string {
	return alias + ".review_pending_at IS NOT NULL"
}

const verificationReason = "Waiting for sender verification in Unibox."

// Derive the hold from unresolved messages so it cannot overwrite an unrelated pause.
const verificationJoin = `
		LEFT JOIN LATERAL (
			SELECT min(v.created_at) AS since FROM unibox_sender_verifications v
			WHERE v.campaign_id = cl.campaign_id AND v.contact_id = cl.contact_id AND v.resolved_at IS NULL
		) verification ON true `

func verificationPendingSQL(alias string) string {
	return "EXISTS (SELECT 1 FROM unibox_sender_verifications v WHERE v.campaign_id = " + alias + ".campaign_id AND v.contact_id = " + alias + ".contact_id AND v.resolved_at IS NULL)"
}

func leadPauseSQL(alias string) string {
	return "(" + liveHold(alias) + " OR " + recoveryPausedLeadSQL(alias) + " OR " + reviewPendingSQL(alias) + ")"
}

func effectiveLeadHold(alias string) string {
	return "(" + leadPauseSQL(alias) + " OR " + verificationPendingSQL(alias) + ")"
}

func recoveryLeadSinceSQL(alias string) string {
	return alias + ".send_outcome_pending_at"
}

// effectiveLeadHoldColumns projects the hold routing reads: a send recovery
// first, then approval, sender verification and the regular hold slot.
func effectiveLeadHoldColumns(alias string) string {
	recovery := recoveryPausedLeadSQL(alias)
	review := reviewPendingSQL(alias)
	return `CASE WHEN ` + recovery + ` THEN ` + recoveryLeadSinceSQL(alias) + ` WHEN ` + review + ` THEN ` + alias + `.review_pending_at WHEN verification.since IS NOT NULL THEN verification.since ELSE ` + alias + `.paused_at END,
		CASE WHEN ` + recovery + ` OR ` + review + ` OR verification.since IS NOT NULL THEN NULL::timestamptz ELSE ` + alias + `.paused_until END,
		CASE WHEN ` + recovery + ` THEN '` + campaignRecoveryReason + `' WHEN ` + review + ` THEN '' WHEN verification.since IS NOT NULL THEN '` + verificationReason + `' ELSE COALESCE(` + alias + `.pause_reason,'') END,
		CASE WHEN ` + recovery + ` THEN 'send_recovery' WHEN ` + review + ` THEN 'review' WHEN verification.since IS NOT NULL THEN 'sender_verification' ELSE COALESCE(` + alias + `.pause_source,'') END`
}

func effectiveLeadHoldJSON(alias string) string {
	return `CASE WHEN ` + recoveryPausedLeadSQL(alias) + ` THEN json_build_object(
		'since',` + recoveryLeadSinceSQL(alias) + `,'until',NULL,'reason','` + campaignRecoveryReason + `','source','send_recovery')
		WHEN ` + reviewPendingSQL(alias) + ` THEN json_build_object('since',` + alias + `.review_pending_at,'until',NULL,'reason','','source','review')
		WHEN ` + verificationPendingSQL(alias) + ` THEN json_build_object(
			'since',(SELECT min(v.created_at) FROM unibox_sender_verifications v WHERE v.campaign_id = ` + alias + `.campaign_id AND v.contact_id = ` + alias + `.contact_id AND v.resolved_at IS NULL),
			'until',NULL,'reason','` + verificationReason + `','source','sender_verification')
		WHEN ` + liveHold(alias) + ` THEN json_build_object('since',` + alias + `.paused_at,'until',` + alias + `.paused_until,
		'reason',COALESCE(` + alias + `.pause_reason,''),'source',COALESCE(` + alias + `.pause_source,'')) END`
}
