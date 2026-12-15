-- Proof fixture for flows/review-queue.flow.ts. Apply after campaign-review.sql
-- to this worktree's isolated rich-seed database only. The recipient is .test
-- and the draft is deliberately unapproved, so this fixture cannot send mail.
BEGIN;

DELETE FROM controlplane_drafts
WHERE id = '10910000-0000-0000-0000-000000000001'
   OR (organization_id = '22222222-0000-0000-0000-000000000001'
       AND source_system = 'qa-proof'
       AND source_external_id = 'review-queue-fixture');

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM campaigns c
        JOIN campaign_leads cl ON cl.campaign_id = c.id
        JOIN contacts ct ON ct.id = cl.contact_id
        WHERE c.id = '44444444-0000-0000-0000-000000000001'
          AND c.organization_id = '22222222-0000-0000-0000-000000000001'
          AND ct.email = 'jonas@acme-robotics.test'
    ) THEN
        RAISE EXCEPTION 'Apply campaign-review.sql before controlplane-review.sql';
    END IF;
END $$;

INSERT INTO controlplane_drafts (
    id, organization_id, campaign_id, contact_id, step_index,
    source, source_system, source_external_id, review_state,
    quality_state, verification_state, priority
)
SELECT '10910000-0000-0000-0000-000000000001',
       '22222222-0000-0000-0000-000000000001',
       c.id, ct.id, 1, 'ingest', 'qa-proof', 'review-queue-fixture',
       'pending_review', 'passed', 'valid', 1
FROM campaigns c
JOIN campaign_leads cl ON cl.campaign_id = c.id
JOIN contacts ct ON ct.id = cl.contact_id
WHERE c.id = '44444444-0000-0000-0000-000000000001'
  AND ct.email = 'jonas@acme-robotics.test';

INSERT INTO controlplane_draft_revisions (
    id, draft_id, revision_no, recipient_email, from_name, reply_to,
    subject, body_text, body_html, render_context, content_hash, created_by
)
VALUES (
    '10910000-0000-0000-0000-000000000002',
    '10910000-0000-0000-0000-000000000001',
    1, 'jonas@acme-robotics.test', 'Sam Rivera', 'sam@warmbly.test',
    'A thought about Acme Robotics'' new line',
    'Hi Jonas,\n\nWe noticed Acme Robotics opened a second assembly line. The team has the draft here for review before anything can be sent.\n\nBest,\nSam',
    '<p>Hi Jonas,</p><p>We noticed Acme Robotics opened a second assembly line. The team has the draft here for review before anything can be sent.</p><p>Best,<br>Sam</p>',
    '{}'::jsonb, repeat('a', 64),
    '11111111-0000-0000-0000-000000000001'
);

UPDATE controlplane_drafts
SET current_revision_id = '10910000-0000-0000-0000-000000000002'
WHERE id = '10910000-0000-0000-0000-000000000001';

INSERT INTO controlplane_quality_runs (
    id, draft_id, revision_id, quality_state, findings, judge_state, judge_findings
)
VALUES (
    '10910000-0000-0000-0000-000000000003',
    '10910000-0000-0000-0000-000000000001',
    '10910000-0000-0000-0000-000000000002',
    'passed', '[]'::jsonb, 'skipped', '[]'::jsonb
);

COMMIT;
