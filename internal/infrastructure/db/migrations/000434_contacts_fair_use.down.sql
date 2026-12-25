UPDATE plans SET max_contacts = 1000    WHERE name = 'Starter' AND max_contacts = 0;
UPDATE plans SET max_contacts = 25000   WHERE name IN ('Grow', 'Grow (Annual)') AND max_contacts = 0;
UPDATE plans SET max_contacts = 1000000 WHERE name = 'Business' AND max_contacts = 0;
UPDATE plans SET max_contacts = 250000  WHERE id = '00000000-0000-0000-0000-0000000000a1' AND max_contacts = 0;
UPDATE plans SET max_contacts = 1000000 WHERE id = '00000000-0000-0000-0000-0000000000a2' AND max_contacts = 0;
