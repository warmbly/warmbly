-- Apply only to this worktree's isolated rich-seed database.
BEGIN;

UPDATE users SET product_tour_completed_at = now()
WHERE id = '11111111-0000-0000-0000-000000000001'
  AND product_tour_completed_at IS NULL;

UPDATE campaigns SET status = 'paused' WHERE id = 'dddd0d00-0000-0000-0000-000000000002';

-- The campaign sends the seeded conversations answer, and one whose campaign was deleted.
INSERT INTO tasks (id, task_type, email_account_id, status, message_id, thread_id, created_at, completed_at)
VALUES
  ('16200000-0000-0000-0000-000000000001', 'campaign', '33333333-0000-0000-0000-0000dddd0001', 'completed', '<qa-send-1@warmbly.test>', 'dev-thread-chloe', now() - interval '20 days', now() - interval '20 days'),
  ('16200000-0000-0000-0000-000000000002', 'campaign', '33333333-0000-0000-0000-0000dddd0001', 'completed', '<qa-send-2@warmbly.test>', 'dev-thread-mira', now() - interval '20 days', now() - interval '20 days'),
  ('16200000-0000-0000-0000-000000000003', 'campaign', '33333333-0000-0000-0000-0000dddd0001', 'completed', '<qa-send-3@warmbly.test>', 'dev-thread-nadia', now() - interval '20 days', now() - interval '20 days'),
  ('16200000-0000-0000-0000-000000000004', 'campaign', '33333333-0000-0000-0000-0000dddd0002', 'completed', '<qa-send-4@warmbly.test>', 'dev-thread-jonas', now() - interval '20 days', now() - interval '20 days'),
  ('16200000-0000-0000-0000-000000000005', 'campaign', '33333333-0000-0000-0000-0000dddd0003', 'completed', '<qa-send-5@warmbly.test>', 'dev-thread-ruben', now() - interval '20 days', now() - interval '20 days'),
  ('16200000-0000-0000-0000-000000000006', 'campaign', '33333333-0000-0000-0000-0000dddd0003', 'completed', '<qa-send-6@warmbly.test>', 'dev-thread-talia-ooo', now() - interval '20 days', now() - interval '20 days')
ON CONFLICT (id) DO NOTHING;

INSERT INTO campaign_tasks (task_id, campaign_id, contact_id)
VALUES
  ('16200000-0000-0000-0000-000000000001', 'dddd0d00-0000-0000-0000-000000000001', '66666666-0000-0000-0000-0000dddc0016'),
  ('16200000-0000-0000-0000-000000000002', 'dddd0d00-0000-0000-0000-000000000001', '66666666-0000-0000-0000-0000dddc0009'),
  ('16200000-0000-0000-0000-000000000003', 'dddd0d00-0000-0000-0000-000000000001', '66666666-0000-0000-0000-0000dddc0017'),
  ('16200000-0000-0000-0000-000000000004', 'dddd0d00-0000-0000-0000-000000000002', '66666666-0000-0000-0000-0000dddc0025'),
  ('16200000-0000-0000-0000-000000000005', 'dddd0d00-0000-0000-0000-000000000002', '66666666-0000-0000-0000-0000dddc0012'),
  ('16200000-0000-0000-0000-000000000006', NULL, NULL)
ON CONFLICT (task_id) DO NOTHING;

COMMIT;
