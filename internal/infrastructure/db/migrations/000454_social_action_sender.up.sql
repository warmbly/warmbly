-- A paused campaign step can pick a sender attached after the original reservation.
ALTER TABLE public.social_actions ADD COLUMN sender_attached_at timestamptz;
