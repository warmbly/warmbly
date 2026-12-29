-- A workspace may link its own GraphKit workspace as a vendor; that connection holds no key.
ALTER TABLE mailbox_vendor_connections DROP CONSTRAINT IF EXISTS mailbox_vendor_connections_vendor_check;
ALTER TABLE mailbox_vendor_connections ADD CONSTRAINT mailbox_vendor_connections_vendor_check
    CHECK (vendor IN ('inboxkit', 'zapmail', 'mailforge', 'infraforge', 'maildoso', 'cheapinboxes', 'scaledmail', 'graphkit')) NOT VALID;
ALTER TABLE mailbox_vendor_connections VALIDATE CONSTRAINT mailbox_vendor_connections_vendor_check;
-- Import the connection's new mailboxes as they appear.
ALTER TABLE mailbox_vendor_connections ADD COLUMN IF NOT EXISTS auto_add boolean NOT NULL DEFAULT false;
