-- For flows/campaign-provider-rules.flow.ts: gives the seeded campaign's leads a mix of inbox providers.
UPDATE contacts c SET esp_resolved_at = now(),
    esp_provider = v.esp, mail_host = v.host
FROM (
    SELECT cl.contact_id, (ARRAY['other', 'outlook', 'gmail', 'gmail'])[1 + n % 4] AS esp,
           (ARRAY['yahoo', 'microsoft365', 'google_workspace', 'gmail'])[1 + n % 4] AS host
    FROM (SELECT contact_id, row_number() OVER (ORDER BY contact_id)::int AS n FROM campaign_leads
          WHERE campaign_id = 'dddd0d00-0000-0000-0000-000000000001') cl
) v
WHERE c.id = v.contact_id;
UPDATE campaigns SET esp_rules = '{}' WHERE id = 'dddd0d00-0000-0000-0000-000000000001';
-- The product tour would cover the page.
UPDATE users SET product_tour_completed_at = now()
WHERE id = '11111111-0000-0000-0000-000000000001' AND product_tour_completed_at IS NULL;
