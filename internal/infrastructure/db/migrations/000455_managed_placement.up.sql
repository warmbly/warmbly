-- NULL means the sender predates admission-time classification.
ALTER TABLE warmup_tokens ADD COLUMN first_conversation boolean;

ALTER TABLE placement_tests
    ADD COLUMN managed_gap_minutes smallint NOT NULL DEFAULT 0,
    DROP CONSTRAINT placement_tests_panel_check,
    ADD CONSTRAINT placement_tests_panel_check
        CHECK (panel IN ('instance', 'workspace', 'cloud', 'managed')) NOT VALID,
    ADD CONSTRAINT placement_tests_managed_check CHECK (
        panel <> 'managed' OR (
            origin = 'manual' AND monitor_id IS NULL AND batch_id IS NULL
            AND compare_group_id IS NULL AND contact_id IS NULL
            AND ((pace = 'spaced' AND managed_gap_minutes BETWEEN 5 AND 60)
                OR (pace = 'quick' AND managed_gap_minutes = 0))
            AND NOT open_tracking AND NOT link_tracking AND body_html = ''
            AND remote_instance_id IS NULL AND remote_test_id IS NULL
        )
    ) NOT VALID;

-- Managed results carry only an opaque slot. Routing stays on this instance.
CREATE TABLE managed_placement_assignments (
    result_id uuid PRIMARY KEY REFERENCES placement_results(id) ON DELETE CASCADE,
    sender_account_id uuid NOT NULL REFERENCES email_accounts(id) ON DELETE CASCADE,
    recipient_account_id uuid NOT NULL REFERENCES email_accounts(id) ON DELETE CASCADE,
    recipient_organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    recipient_digest bytea NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    started_at timestamptz,
    early_message_digest bytea,
    early_landing text CHECK (early_landing IN ('inbox','promotions','other','spam','unknown','archive','custom')),
    early_observed_at timestamptz,
    CHECK (sender_account_id <> recipient_account_id)
);

CREATE INDEX managed_placement_pair ON managed_placement_assignments (sender_account_id, recipient_account_id);
CREATE INDEX managed_placement_inbound ON managed_placement_assignments (recipient_account_id, created_at);
CREATE INDEX managed_placement_retention ON managed_placement_assignments (created_at);
CREATE INDEX managed_placement_recipient_org ON managed_placement_assignments (recipient_organization_id);
