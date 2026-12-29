ALTER TABLE campaigns
    ADD COLUMN priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('low', 'normal', 'high')),
    ADD COLUMN allocation_mode text NOT NULL DEFAULT 'smart' CHECK (allocation_mode IN ('smart', 'weighted', 'reserved')),
    ADD COLUMN allocation_weight integer NOT NULL DEFAULT 0 CHECK (allocation_weight BETWEEN 0 AND 100),
    ADD COLUMN reserved_slots integer NOT NULL DEFAULT 0 CHECK (reserved_slots BETWEEN 0 AND 1000);
