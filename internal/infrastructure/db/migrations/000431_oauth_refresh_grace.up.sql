-- When the refresh token last rotated, and that rotation's pair sealed under a key only the replaced token derives.
ALTER TABLE oauth_access_grants ADD COLUMN IF NOT EXISTS refresh_rotated_at timestamptz;
ALTER TABLE oauth_access_grants ADD COLUMN IF NOT EXISTS refresh_replay_sealed text;
-- Why a grant ended. NULL on grants revoked before this column existed.
ALTER TABLE oauth_access_grants ADD COLUMN IF NOT EXISTS revoked_reason text;
ALTER TABLE oauth_access_grants DROP CONSTRAINT IF EXISTS oauth_access_grants_revoked_reason_check;
ALTER TABLE oauth_access_grants ADD CONSTRAINT oauth_access_grants_revoked_reason_check
    CHECK (revoked_reason IN ('refresh_token_reuse', 'client_revoked', 'member_revoked', 'workspace_revoked',
        'member_removed', 'password_changed', 'operator_revoked')) NOT VALID;
