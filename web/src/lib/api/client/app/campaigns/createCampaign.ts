import type Campaign from "@/lib/api/models/app/campaigns/Campaign";
import type { EspRules } from "@/lib/api/models/app/campaigns/Campaign";
import type { SenderAllocation } from "@/lib/api/models/app/campaigns/SenderCapacity";
import Request from "../../Request";

// Wire shape for POST /campaigns. Everything other than `name` is optional;
// the backend fills defaults for anything we don't send. The wizard sends
// the full payload in one shot so we never leave a half-configured campaign.
export interface CreateCampaignInput extends Partial<SenderAllocation> {
    name: string;
    description?: string;

    // Sending rules / tracking
    stop_on_reply?: boolean;
    stop_on_meeting?: boolean;
    stop_on_company_reply?: boolean;
    max_per_company?: number;
    exclude_contacted?: boolean;
    open_tracking?: boolean;
    link_tracking?: boolean;
    utm_tracking?: boolean;
    utm_source?: string;
    utm_medium?: string;
    utm_campaign?: string;
    text_only?: boolean;
    daily_limit?: number;
    unsubscribe_header?: boolean;
    risky_emails?: boolean;

    cc?: string[];
    bcc?: string[];

    // Schedule
    start_date?: string | null;
    end_date?: string | null;
    timezone?: string;
    timezone_mode?: 'campaign' | 'recipient';
    days?: number;
    start_time?: string;
    end_time?: string;

    // Sender pool (existing user-owned tag/folder UUIDs)
    email_tag_ids?: string[];
    folder_ids?: string[];

    // Net-new send controls (all optional; backend defaults reproduce today's behavior)
    sender_strategy?: 'tags' | 'explicit';
    rotation_mode?: 'weighted' | 'round_robin' | 'least_recently_used';
    follow_up_sender?: 'same' | 'same_domain' | 'rotate';
    ramp_enabled?: boolean;
    ramp_start?: number;
    ramp_increment?: number;
    ramp_ceiling?: number;
    warmup_graduation?: boolean;
    esp_match_mode?: 'off' | 'prefer' | 'strict';
    esp_rules?: EspRules;
    max_new_leads_per_day?: number;
    prioritize_new_leads?: boolean;
    // Minutes to hold a contact's first email after they enter the campaign.
    entry_delay_minutes?: number;
    continuous?: boolean;
    tracking_domain?: string;

    // Initial sequences (ordered)
    steps?: Array<{
        name: string;
        subject: string;
        body_plain: string;
        // Optional: leave it off for a plain-text step and the backend renders
        // the HTML part from body_plain, keeping the line structure and turning
        // bare URLs into links so click tracking has hrefs to wrap.
        body_html?: string;
        body_sync?: boolean;
        body_code?: boolean;
        wait_after?: number;
        // Reply in the contact's existing conversation instead of starting a
        // new one. Defaults to true, which is what makes a follow-up a
        // follow-up.
        thread_reply?: boolean;
    }>;

    // A/B variants for the first step
    variants?: Array<{
        name: string;
        weight?: number;
        subject?: string;
        body_html?: string;
        body_plain?: string;
        is_control?: boolean;
        is_active?: boolean;
    }>;
}

export default async function createCampaign(input: CreateCampaignInput): Promise<Campaign> {
    return await Request<Campaign>({
        method: "POST",
        url: `/campaigns`,
        data: input,
        authorization: true,
    });
}
