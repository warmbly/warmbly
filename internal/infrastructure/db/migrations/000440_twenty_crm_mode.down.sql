-- Rollback is only safe before Twenty has been activated. The deployment
-- operator must ensure the provider is quiesced and the tables are empty.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM twenty_operation_ledger LIMIT 1)
       OR EXISTS (SELECT 1 FROM twenty_pull_checkpoints LIMIT 1)
       OR EXISTS (SELECT 1 FROM twenty_field_bindings LIMIT 1)
       OR EXISTS (SELECT 1 FROM twenty_target_bindings LIMIT 1)
       OR EXISTS (SELECT 1 FROM crm_settings WHERE provider = 'twenty')
       OR EXISTS (SELECT 1 FROM crm_external_links WHERE provider = 'twenty')
       OR EXISTS (SELECT 1 FROM crm_contact_records WHERE provider = 'twenty')
       OR EXISTS (SELECT 1 FROM crm_owners WHERE provider = 'twenty')
       OR EXISTS (SELECT 1 FROM crm_sync_jobs WHERE provider = 'twenty')
       OR EXISTS (SELECT 1 FROM crm_sync_cursors WHERE provider = 'twenty') THEN
        RAISE EXCEPTION 'cannot roll back Twenty CRM state while rows or active settings exist';
    END IF;
END $$;

DROP TABLE IF EXISTS twenty_pull_checkpoints;
DROP TABLE IF EXISTS twenty_operation_ledger;
DROP TABLE IF EXISTS twenty_field_bindings;
DROP TABLE IF EXISTS twenty_target_bindings;

ALTER TABLE crm_settings DROP CONSTRAINT IF EXISTS crm_settings_provider_check;
ALTER TABLE crm_settings ADD CONSTRAINT crm_settings_provider_check CHECK (provider IN ('native', 'hubspot', 'pipedrive'));
ALTER TABLE crm_external_links DROP CONSTRAINT IF EXISTS crm_external_links_provider_check;
ALTER TABLE crm_external_links ADD CONSTRAINT crm_external_links_provider_check CHECK (provider IN ('hubspot', 'pipedrive'));
ALTER TABLE crm_contact_records DROP CONSTRAINT IF EXISTS crm_contact_records_provider_check;
ALTER TABLE crm_contact_records ADD CONSTRAINT crm_contact_records_provider_check CHECK (provider IN ('hubspot', 'pipedrive'));
ALTER TABLE crm_owners DROP CONSTRAINT IF EXISTS crm_owners_provider_check;
ALTER TABLE crm_owners ADD CONSTRAINT crm_owners_provider_check CHECK (provider IN ('hubspot', 'pipedrive'));
ALTER TABLE crm_sync_jobs DROP CONSTRAINT IF EXISTS crm_sync_jobs_provider_check;
ALTER TABLE crm_sync_jobs ADD CONSTRAINT crm_sync_jobs_provider_check CHECK (provider IN ('hubspot', 'pipedrive'));
ALTER TABLE crm_sync_cursors DROP CONSTRAINT IF EXISTS crm_sync_cursors_provider_check;
ALTER TABLE crm_sync_cursors ADD CONSTRAINT crm_sync_cursors_provider_check CHECK (provider IN ('hubspot', 'pipedrive'));
