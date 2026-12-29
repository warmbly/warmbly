CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_placement_results_observation
    ON placement_results (seed_account_id)
    WHERE seed_account_id IS NOT NULL AND folder IN ('pending', 'missing') AND first_folder IS NULL;
