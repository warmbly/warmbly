SET LOCAL lock_timeout = '10s';

-- Every settings change bumps this. An approval stores the version it was
-- made under, so editing review settings or their policy holds old approvals.
ALTER TABLE controlplane_campaign_settings
    ADD COLUMN IF NOT EXISTS settings_version integer NOT NULL DEFAULT 1;
