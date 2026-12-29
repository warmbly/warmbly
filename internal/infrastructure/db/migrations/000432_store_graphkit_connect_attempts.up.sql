-- One-click GraphKit connects an admin started and has not finished; any replica can finish one.
-- code_verifier is the PKCE verifier, sealed under CREDENTIALS_ENCRYPTION_KEY. A row is spent once, and expires with its session.
CREATE TABLE IF NOT EXISTS public.store_graphkit_connect_attempts (
    session_id text PRIMARY KEY,
    code_verifier text NOT NULL,
    mode text NOT NULL CHECK (mode IN ('live', 'test')),
    api_url text NOT NULL,
    started_by uuid NOT NULL REFERENCES public.users (id) ON DELETE CASCADE,
    expires_at timestamptz NOT NULL,
    used_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now()
);
