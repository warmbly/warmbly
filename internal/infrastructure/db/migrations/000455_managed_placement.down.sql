-- Never turn an outstanding network test into a dedicated-panel send.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM placement_tests WHERE panel = 'managed') THEN
        RAISE EXCEPTION 'Managed test records require the expanded placement schema';
    END IF;
END $$;

DROP TABLE managed_placement_assignments;
ALTER TABLE placement_tests
    DROP CONSTRAINT placement_tests_managed_check,
    DROP COLUMN managed_gap_minutes,
    DROP CONSTRAINT placement_tests_panel_check,
    ADD CONSTRAINT placement_tests_panel_check CHECK (panel IN ('instance', 'workspace', 'cloud'));
ALTER TABLE warmup_tokens DROP COLUMN first_conversation;
