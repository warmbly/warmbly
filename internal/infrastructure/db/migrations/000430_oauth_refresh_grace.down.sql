ALTER TABLE oauth_access_grants DROP CONSTRAINT IF EXISTS oauth_access_grants_revoked_reason_check;
ALTER TABLE oauth_access_grants DROP COLUMN IF EXISTS revoked_reason;
ALTER TABLE oauth_access_grants DROP COLUMN IF EXISTS refresh_replay_sealed;
ALTER TABLE oauth_access_grants DROP COLUMN IF EXISTS refresh_rotated_at;
