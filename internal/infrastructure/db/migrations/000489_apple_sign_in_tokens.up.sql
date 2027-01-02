-- Apple refresh tokens, kept only so account deletion can revoke the sign-in
-- at Apple. Deleting the user leaves the row with no owner, which is the
-- queue the revocation job works through.
CREATE TABLE IF NOT EXISTS apple_sign_in_tokens (
    id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id              uuid REFERENCES users (id) ON DELETE SET NULL,
    -- The bundle ID or Services ID the token was issued to; Apple revokes it only for that client.
    client_id            text NOT NULL,
    refresh_token_sealed text NOT NULL,
    attempts             integer NOT NULL DEFAULT 0,
    next_attempt_at      timestamptz NOT NULL DEFAULT NOW(),
    updated_at           timestamptz NOT NULL DEFAULT NOW()
);

CREATE UNIQUE INDEX IF NOT EXISTS apple_sign_in_tokens_user_client_idx
    ON apple_sign_in_tokens (user_id, client_id);

CREATE INDEX IF NOT EXISTS apple_sign_in_tokens_ownerless_idx
    ON apple_sign_in_tokens (next_attempt_at) WHERE user_id IS NULL;
