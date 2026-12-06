-- The product tour would cover the page; the flow records warmup volume, not the tour.
UPDATE users SET product_tour_completed_at = now()
WHERE id = '11111111-0000-0000-0000-000000000001' AND product_tour_completed_at IS NULL;
-- Start from a mailbox warming on the recommended ramp that never chose a mode, so it reads as Automatic.
UPDATE email_accounts
SET warmup = COALESCE(warmup, now() - interval '20 days'), warmup_paused_at = NULL,
    warmup_base = 10, warmup_increase = 1, warmup_max = 40, warmup_volume_mode = NULL
WHERE email = 'dev.outbound@warmbly.test';
