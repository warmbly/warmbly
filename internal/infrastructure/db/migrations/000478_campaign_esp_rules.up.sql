-- Per recipient provider sending rules (models.ESPRules), keyed by google, microsoft, other or a mail_host. '{}' has no rules.
ALTER TABLE campaigns
    ADD COLUMN esp_rules jsonb NOT NULL DEFAULT '{}'::jsonb
    CONSTRAINT campaigns_esp_rules_object CHECK (jsonb_typeof(esp_rules) = 'object');
