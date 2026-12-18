-- Mailbox management has its own consent and never changes an existing connection's grant.
INSERT INTO oauth_applications (
    id, name, description, website_url, client_id, redirect_uris, allowed_webhook_domains, scopes, is_public, status
) VALUES (
    '7e2e17ba-bd6e-4dbd-9b96-2d46d725b802', 'GraphKit Mailboxes',
    'Manage this workspace’s mailboxes from GraphKit, including through its connected AI tools.',
    'https://graphkit.com', 'wmcid_graphkit_mailboxes',
    ARRAY['https://api.graphkit.com/email-oauth/warmbly/callback'], ARRAY[]::text[],
    (1 << 0) | (1 << 5), true, 'issuer_bound'
);
