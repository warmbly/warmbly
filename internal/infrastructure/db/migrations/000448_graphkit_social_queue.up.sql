-- The original queue identity survives a later disconnect. A null identity uses the instance partner.
ALTER TABLE public.social_actions ADD COLUMN graphkit_connection_id uuid;
