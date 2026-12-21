-- Refuse rollback while Phase 2 cutover or relation state is populated.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM twenty_cutover_runs LIMIT 1)
       OR EXISTS (SELECT 1 FROM twenty_cutover_stage_rows LIMIT 1)
       OR EXISTS (SELECT 1 FROM twenty_relation_links LIMIT 1)
       OR EXISTS (SELECT 1 FROM crm_external_links WHERE object_type IN ('contact', 'company') LIMIT 1) THEN
        RAISE EXCEPTION 'cannot roll back Twenty full sync while Phase 2 state is populated';
    END IF;
END $$;

DROP TABLE IF EXISTS twenty_relation_links;
DROP TABLE IF EXISTS twenty_cutover_stage_rows;
DROP TABLE IF EXISTS twenty_cutover_runs;

ALTER TABLE crm_external_links DROP CONSTRAINT IF EXISTS crm_external_links_object_type_check;
ALTER TABLE crm_external_links
    ADD CONSTRAINT crm_external_links_object_type_check
    CHECK (object_type IN ('deal', 'task', 'note', 'pipeline', 'stage', 'email', 'meeting'));
