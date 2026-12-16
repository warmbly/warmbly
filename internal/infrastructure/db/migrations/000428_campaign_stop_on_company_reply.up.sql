-- Off by default: a reply from a lead's colleague stops that lead only when the campaign asks for it.
ALTER TABLE campaigns ADD COLUMN IF NOT EXISTS stop_on_company_reply boolean NOT NULL DEFAULT false;
