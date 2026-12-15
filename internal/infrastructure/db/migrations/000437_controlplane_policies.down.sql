ALTER TABLE controlplane_campaign_settings
    DROP COLUMN IF EXISTS risk_policy_id,
    DROP COLUMN IF EXISTS quality_policy_id;

DROP TABLE IF EXISTS controlplane_policies;
