package settings

import (
	"context"
	"log"
	"time"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"github.com/warmbly/warmbly/internal/version"
	"golang.org/x/mod/semver"
)

const messageBodyRollout = "unibox.message_body_rollout"

func stableRelease(v string) bool {
	return v != "" && semver.Canonical(v) == v && semver.Prerelease(v) == ""
}

// Check the previous registration before this backend replaces it. Blob-only releases clear the reader on boot.
func PrepareMessageBodies(ctx context.Context, d *db.DB, provider string) map[string]any {
	release := version.Version
	if !stableRelease(release) {
		return nil
	}
	if config.MessageBodyStore() == "auto" {
		var previous string
		err := d.QueryRow(ctx, `SELECT COALESCE((SELECT config->>'message_body_reader'
			FROM storage_backends WHERE kind='blob' AND provider=$1 AND is_active), '')`, provider).Scan(&previous)
		if err == nil && !stableRelease(previous) {
			// A rollback through a blob-only backend starts a new compatibility window.
			_, err = d.Exec(ctx, `DELETE FROM admin_settings WHERE key=$1 AND value ? 'reader'`, messageBodyRollout)
		} else if err == nil && semver.Compare(release, previous) > 0 {
			// A second replica or a migration task alone cannot advance the rollout.
			_, err = d.Exec(ctx, `UPDATE admin_settings SET value='{"ready":true}', updated_at=now()
				WHERE key=$1 AND value->>'reader'=$2 AND EXISTS (
					SELECT 1 FROM storage_backends WHERE kind='blob' AND provider=$3 AND is_active
					  AND config->>'message_body_reader'=$2)`, messageBodyRollout, previous, provider)
		}
		if err != nil {
			log.Print("Message body upgrade could not confirm the prior release, keeping compatible writes")
		}
	}
	return map[string]any{"message_body_reader": release}
}

// Only an elected backend with an open listener can become the next release's rollback target.
func RecordMessageBodyReader(ctx context.Context, d *db.DB, serving <-chan struct{}) {
	if !stableRelease(version.Version) {
		return
	}
	select {
	case <-ctx.Done():
		return
	case <-serving:
	}
	_, err := d.Exec(ctx, `INSERT INTO admin_settings AS s(key,value)
		VALUES ($1,jsonb_build_object('reader',$2::text))
		ON CONFLICT (key) DO UPDATE SET value=EXCLUDED.value,updated_at=now()
		WHERE NOT s.value @> '{"ready":true}' AND s.value IS DISTINCT FROM EXCLUDED.value`,
		messageBodyRollout, version.Version)
	if err != nil && ctx.Err() == nil {
		log.Print("Could not record this release as a compatible message body reader")
	}
}

// LoadMessageBodies reads the backend decision without promoting it, including for offline workspace imports.
func LoadMessageBodies(ctx context.Context, d *db.DB) bool {
	if config.MessageBodyStore() != "auto" {
		return config.PostgresMessageBodies()
	}
	var ready bool
	err := d.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM admin_settings
		WHERE key=$1 AND value @> '{"ready":true}')`, messageBodyRollout).Scan(&ready)
	if err != nil && ctx.Err() == nil {
		log.Print("Message body storage decision unavailable, using blobs")
	}
	config.SetMessageBodiesReady(ready)
	return ready
}

// A consumer can start before the backend. Stop checking once the decision is permanent.
func StartMessageBodies(ctx context.Context, d *db.DB) {
	if LoadMessageBodies(ctx, d) {
		log.Print("Message body storage using Postgres")
		return
	}
	if config.MessageBodyStore() != "auto" {
		log.Print("Message body storage using blobs")
		return
	}
	log.Print("Message body storage keeping blob writes for rollback while inbox history copies to Postgres")
	go func() {
		ticker := time.NewTicker(time.Minute)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				if LoadMessageBodies(ctx, d) {
					log.Print("Message body storage switched to Postgres")
					return
				}
			}
		}
	}()
}
