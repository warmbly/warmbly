-- Intentionally keeps the 0..10000 CHECK: the previous release reads values above 1000,
-- and restoring the 1000 ceiling would mean rewriting values the new release accepted.
SELECT 1;
