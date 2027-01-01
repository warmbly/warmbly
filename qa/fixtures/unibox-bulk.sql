-- 1,300 synthetic conversations in the seeded workspace's Inbox, for flows/unibox-bulk.flow.ts.
-- Re-runnable: it puts back what an earlier recording filed.
BEGIN;
DELETE FROM unibox_emails WHERE thread_id LIKE 'qa-bulk-%';
UPDATE users SET product_tour_completed_at = COALESCE(product_tour_completed_at, now()) WHERE email = 'dev@warmbly.com';

WITH words AS (
  SELECT
    ARRAY['Amelia','Noah','Priya','Lucas','Ingrid','Mateo','Sofia','Kenji','Freya','Omar','Clara','Elias','Naomi','Tomas','Leila','Hugo','Anika','Jonas','Marta','Felix','Yara','Oscar','Talia'] AS first,
    ARRAY['Hart','Lindqvist','Okafor','Moreau','Tanaka','Silva','Novak','Brandt','Keller','Rossi','Farah','Doyle','Vance','Petrov','Nakamura','Costa','Berg','Osei','Walsh'] AS last,
    ARRAY['Northfield','Brightline','Copperleaf','Juniper Labs','Fieldstone','Halcyon','Tidewater','Oakridge','Polaris','Redwood','Silverpine','Larkspur','Kestrel','Summit Row','Bluepeak','Marlowe','Everline'] AS company,
    ARRAY['Re: Quick question about outbound at %s','Re: Following up on pricing for %s','Re: Intro call with %s','Re: %s and reply rates','Re: Ideas for the %s sales team','Re: Next steps with %s','Re: Onboarding timeline for %s'] AS subject,
    ARRAY[
      'Thanks for reaching out. Could you send over a short overview before we book a call?',
      'This looks useful. What does the setup look like for a team of twelve?',
      'We already have a tool for this, but the contract ends in spring. Try me again then.',
      'Tuesday or Wednesday afternoon works. Send an invite and I will bring our ops lead.',
      'I am not the right person for this. I have copied in the colleague who runs outbound.',
      'Pricing makes sense. Is there a monthly option while we test it?',
      'Can you share a customer example from our industry?',
      'Not a priority this quarter, but I would like to stay in touch.',
      'We talked it over internally and would like to go ahead with a small pilot.',
      'Quick one: does this work with shared mailboxes?',
      'Appreciate the follow up. I will read it properly this week.'] AS snippet
), rows AS (
  SELECT i, now() - interval '20 minutes' - i * interval '37 minutes' AS at,
    first[1 + i % 23] AS f, last[1 + i % 19] AS l, company[1 + i % 17] AS c, subject[1 + i % 7] AS s, snippet[1 + i % 11] AS b
  FROM words, generate_series(1, 1300) i
), boxes AS (
  SELECT a.id, a.user_id, a.email, row_number() OVER (ORDER BY a.email) - 1 AS n, count(*) OVER () AS total
  FROM email_accounts a WHERE a.email LIKE 'dev.%@warmbly.test'
)
INSERT INTO unibox_emails (id, user_id, email_id, uid, thread_id, message_id, from_addr, to_addr, subject, snippet, size, internal_date, sent_date, seen, folder)
SELECT gen_random_uuid(), b.user_id, b.id, 100000 + r.i, 'qa-bulk-' || r.i, '<qa-bulk-' || r.i || '@example.test>',
  ARRAY[format('%s %s <%s.%s@%s.test>', r.f, r.l, lower(r.f), lower(r.l), lower(replace(r.c, ' ', '-')))],
  ARRAY[b.email], format(r.s, r.c), r.b, length(r.b), r.at, r.at, r.i % 4 <> 0, 'inbox'
FROM rows r JOIN boxes b ON b.n = r.i % b.total;
COMMIT;
