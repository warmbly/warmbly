CREATE INDEX CONCURRENTLY IF NOT EXISTS reply_intents_task_id_idx
    ON public.reply_intents (task_id) WHERE task_id IS NOT NULL;
