CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_tasks_warmup_executor_started
    ON tasks (send_executor_started_at)
    WHERE task_type = 'warmup' AND send_executor_started_at IS NOT NULL;
