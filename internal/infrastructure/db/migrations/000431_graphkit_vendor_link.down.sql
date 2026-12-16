ALTER TABLE mailbox_vendor_connections DROP COLUMN IF EXISTS auto_add;
ALTER TABLE mailbox_vendor_connections DROP CONSTRAINT IF EXISTS mailbox_vendor_connections_vendor_check;
ALTER TABLE mailbox_vendor_connections ADD CONSTRAINT mailbox_vendor_connections_vendor_check
    CHECK (vendor IN ('inboxkit', 'zapmail', 'mailforge', 'infraforge', 'maildoso', 'cheapinboxes', 'scaledmail')) NOT VALID;
