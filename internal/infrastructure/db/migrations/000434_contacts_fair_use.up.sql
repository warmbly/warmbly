-- Paid plans hold contacts under fair use: 0 means no plan cap, so the product ceiling (config.HardCapContacts) applies.
UPDATE plans SET max_contacts = 0
WHERE name IN ('Starter', 'Grow', 'Grow (Annual)', 'Business') AND max_contacts > 0;

UPDATE plans SET max_contacts = 0
WHERE id IN ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000a2') AND max_contacts > 0;
