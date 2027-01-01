-- Alone in its file for CONCURRENTLY. Finds a stored message's provider key by its internal id, for the warmup mail retention listing.
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_email_message_map_email_internal
    ON public.email_message_map (email_id, id);
