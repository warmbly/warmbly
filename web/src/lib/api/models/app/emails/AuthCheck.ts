// Result of the mailbox auth check: a live SPF/DKIM/DMARC validation of the
// sending domain. GET /emails/:id/auth-check reports it; POST records it, which
// is what clears the cold-send and warmup gate after a DNS fix.
//
// DNS discovery does not verify actual-message authentication or route TLS.
export default interface AuthCheck {
    domain: string;
    spf_found: boolean;
    /**
     * Positive-only: true when a key was found at one of the probed selectors.
     * False means none answered, which is not evidence the domain has no DKIM,
     * so read dkim_status rather than negating this.
     */
    dkim_found: boolean;
    /**
     * "found" or "undetermined". A DKIM key sits at a selector its owner chose
     * and DNS cannot list the selectors under a domain, so the check derives
     * candidates from the domain's SPF and MX records plus a default set. A
     * miss is unverified, never missing.
     */
    dkim_status: "found" | "undetermined";
    dmarc_found: boolean;
    dmarc_policy: string;
    /**
     * Where the DMARC record was found, and whether it belongs to a parent
     * domain. A dedicated sending subdomain with no record of its own is
     * covered by its organizational domain's policy (RFC 7489), so this says
     * "acme.com" for a mail.acme.com mailbox that inherits.
     */
    dmarc_domain?: string;
    dmarc_inherited: boolean;
    all_aligned: boolean;
    summary: string;
    dkim_selectors?: string[];
    spf_record?: string;
    /** Every SPF record, only when the domain publishes more than one. A warning: it never stops sending. */
    spf_records?: string[];
    /** Those records combined into one; absent when combining them could change what they allow. */
    spf_merged_record?: string;
    /** True when DNS could not answer, so the result is unknown, not failing. */
    lookup_error: boolean;
	reserved?: boolean;
	evidence_scope?: "dns_discovery";
	observed_authentication?: "unknown";
	readiness?: { component: string; state: string; reason: string }[];
}
