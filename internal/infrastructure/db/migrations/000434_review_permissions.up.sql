SET LOCAL lock_timeout = '10s';

-- Pre-000434 rows store uint16 bits in signed SMALLINT. Widen in the same
-- statement that removes the sign, so a 0xFFFF mask never has to round-trip
-- through a SMALLINT on the way to INTEGER.
ALTER TABLE organization_members
    ALTER COLUMN permissions TYPE integer USING (permissions::int & 65535);

ALTER TABLE organization_invitations
    ALTER COLUMN permissions TYPE integer USING (permissions::int & 65535);

-- Admin-like sets keep "everything except transfer" after review and approve
-- become defined bits. 61439 is the pre-000434 Admin mask.
UPDATE organization_roles
SET permissions = permissions | 196608
WHERE (permissions & 61439) = 61439;

UPDATE organization_members
SET permissions = permissions | 196608
WHERE lower(role) IN ('owner', 'admin')
   OR role_id IN (SELECT id FROM organization_roles WHERE (permissions & 61439) = 61439);

UPDATE organization_invitations
SET permissions = permissions | 196608
WHERE lower(role) IN ('owner', 'admin')
   OR role_id IN (SELECT id FROM organization_roles WHERE (permissions & 61439) = 61439);

-- A seeded role, not a membership flag: workspaces can rename, edit or delete
-- it like any other role. Existing orgs get it here; new orgs get it from
-- models.DefaultSeedRoles.
INSERT INTO organization_roles (organization_id, name, description, permissions, color)
SELECT o.id, 'Reviewer', 'Reviews and approves campaign email content before it sends.', 199712, '#0ea5e9'
FROM organizations o
ON CONFLICT (organization_id, name) DO NOTHING;
