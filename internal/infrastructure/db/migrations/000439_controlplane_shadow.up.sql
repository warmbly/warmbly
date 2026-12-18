SET LOCAL lock_timeout = '10s';

-- Shadow mode renders and evaluates every send without holding it. It is the
-- staging step before enforcement.
ALTER TABLE controlplane_campaign_settings
    ADD COLUMN IF NOT EXISTS shadow boolean NOT NULL DEFAULT false;
