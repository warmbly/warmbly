-- Validate the CHECK 000426 added NOT VALID, in its own transaction so the scan takes only SHARE UPDATE EXCLUSIVE.
ALTER TABLE campaigns VALIDATE CONSTRAINT campaigns_max_new_leads_per_day_range;
