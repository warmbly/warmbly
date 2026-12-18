SET LOCAL lock_timeout = '10s';

DELETE FROM organization_roles
WHERE name = 'Reviewer'
  AND description = 'Reviews and approves campaign email content before it sends.';

UPDATE organization_roles
SET permissions = permissions & ~196608;

UPDATE organization_members
SET permissions = permissions & ~196608;

UPDATE organization_invitations
SET permissions = permissions & ~196608;

-- Restore the signed SMALLINT representation, keeping bit 15 addressable.
ALTER TABLE organization_members
    ALTER COLUMN permissions TYPE smallint USING (
        ((permissions & 65535) - CASE WHEN (permissions & 32768) <> 0 THEN 65536 ELSE 0 END)::smallint
    );

ALTER TABLE organization_invitations
    ALTER COLUMN permissions TYPE smallint USING (
        ((permissions & 65535) - CASE WHEN (permissions & 32768) <> 0 THEN 65536 ELSE 0 END)::smallint
    );
