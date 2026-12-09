-- Narrow the provider CHECKs only when no Scavio row exists: a NOT VALID CHECK still binds UPDATEs,
-- so narrowing past a Scavio row would refuse the previous release's writes to it. Rows are never touched.
SET LOCAL lock_timeout = '10s';
LOCK TABLE lead_searches, leads IN ACCESS EXCLUSIVE MODE;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM lead_searches WHERE provider = 'scavio')
       OR EXISTS (SELECT 1 FROM leads WHERE provider = 'scavio') THEN
        RETURN;
    END IF;
    ALTER TABLE lead_searches DROP CONSTRAINT IF EXISTS lead_searches_provider_check;
    ALTER TABLE lead_searches
        ADD CONSTRAINT lead_searches_provider_check CHECK (provider IN ('osm', 'google_places', 'foursquare', 'outscraper')) NOT VALID;
    ALTER TABLE leads DROP CONSTRAINT IF EXISTS leads_provider_check;
    ALTER TABLE leads
        ADD CONSTRAINT leads_provider_check CHECK (provider IN ('osm', 'google_places', 'foursquare', 'outscraper')) NOT VALID;
END $$;
