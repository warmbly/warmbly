package repository

import (
	"context"
	"errors"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/app/cipher"
	"github.com/warmbly/warmbly/internal/app/mailcred"
	"github.com/warmbly/warmbly/internal/infrastructure/db"
)

// MailboxCredentialResealer reseals stored mailbox credentials under the configured sealing.
type MailboxCredentialResealer interface {
	// ResealMailboxCredentials reseals up to limit mailboxes after the cursor and returns the next cursor, uuid.Nil when done.
	ResealMailboxCredentials(ctx context.Context, after uuid.UUID, limit int) (next uuid.UUID, resealed, failed int, err error)
}

// staleCredentialSQL matches a column whose value mailcred.Sealer.Reseal would rewrite.
func staleCredentialSQL(col string, creds *mailcred.Sealer, personal, legacyPlaintext bool) string {
	const anyBound = `LIKE 'dek1:_.%'`
	if creds.SealsForOrganizations() && !personal {
		switch creds.Binding {
		case mailcred.BindingOn:
			return col + ` NOT LIKE '` + mailcred.OrgBoundPrefix + `%'`
		case mailcred.BindingUnbind:
			return `(` + col + ` NOT LIKE '` + mailcred.OrgPrefix + `%' OR ` + col + ` ` + anyBound + `)`
		}
		return `(` + col + ` NOT LIKE '` + mailcred.OrgPrefix + `%' OR ` + col + ` LIKE '` + mailcred.InstanceBoundPrefix + `%')`
	}
	if creds.Binding == mailcred.BindingOn {
		return `(` + col + ` <> '' AND ` + col + ` NOT ` + anyBound + `)`
	}
	out := `false`
	if creds.Binding == mailcred.BindingUnbind {
		out = col + ` ` + anyBound
	}
	if legacyPlaintext {
		out = `(` + out + ` OR (` + col + ` <> '' AND ` + col + ` NOT LIKE '` + mailcred.OrgPrefix + `%' AND ` + col + ` !~ '^[0-9a-f]+$'))`
	}
	return out
}

var credentialsUseOrgKeySQL = func() string {
	orgSealed := func(fields []mailcred.Field) string {
		conds := make([]string, len(fields))
		for i, f := range fields {
			// A bare prefix is a blank value and needs no key.
			conds[i] = `(` + string(f) + ` LIKE '` + mailcred.OrgPrefix + `_%' AND ` + string(f) + ` NOT LIKE '` + mailcred.InstanceBoundPrefix + `%')`
		}
		return strings.Join(conds, " OR ")
	}
	return `SELECT EXISTS (SELECT 1 FROM email_accounts_smtp_imap WHERE email_account_id = $1 AND (` + orgSealed(mailcred.SMTPIMAPFields) + `))
		OR EXISTS (SELECT 1 FROM email_accounts_oauth WHERE email_account_id = $1 AND (` + orgSealed(mailcred.OAuthFields) + `))`
}()

// resealCandidatesSQL pages the mailboxes holding a value outside the configured format.
func resealCandidatesSQL(creds *mailcred.Sealer) string {
	holdsStale := func(personal bool) string {
		stale := func(alias string, fields []mailcred.Field, legacyPlaintext bool) string {
			conds := make([]string, len(fields))
			for i, f := range fields {
				conds[i] = staleCredentialSQL(alias+"."+string(f), creds, personal, legacyPlaintext)
			}
			return strings.Join(conds, " OR ")
		}
		return `(EXISTS (SELECT 1 FROM email_accounts_smtp_imap s WHERE s.email_account_id = ea.id AND (` + stale("s", mailcred.SMTPIMAPFields, false) + `))
		OR EXISTS (SELECT 1 FROM email_accounts_oauth o WHERE o.email_account_id = ea.id AND (` + stale("o", mailcred.OAuthFields, true) + `)))`
	}
	where := `(ea.organization_id IS NOT NULL AND ` + holdsStale(false) + `)`
	// A personal mailbox only ever uses the instance key.
	if creds.Instance != nil {
		where += ` OR (ea.organization_id IS NULL AND ` + holdsStale(true) + `)`
	}
	return `SELECT ea.id, ea.organization_id FROM email_accounts ea WHERE ea.id > $1 AND (` + where + `) ORDER BY ea.id LIMIT $2`
}

// ResealMailboxCredentials rewrites values outside the configured sealing and binding, including plaintext OAuth tokens.
func (r *emailRepository) ResealMailboxCredentials(ctx context.Context, after uuid.UUID, limit int) (uuid.UUID, int, int, error) {
	if !r.Creds.Reseals() {
		return uuid.Nil, 0, 0, nil
	}
	query := resealCandidatesSQL(r.Creds)
	rows, err := r.DB.Query(ctx, query, after, limit)
	if err != nil {
		db.CaptureError(err, query, nil, "query")
		return uuid.Nil, 0, 0, err
	}
	type candidate struct {
		id  uuid.UUID
		org *uuid.UUID
	}
	var batch []candidate
	for rows.Next() {
		var c candidate
		if err := rows.Scan(&c.id, &c.org); err != nil {
			rows.Close()
			return uuid.Nil, 0, 0, err
		}
		batch = append(batch, c)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return uuid.Nil, 0, 0, err
	}

	resealed, failed := 0, 0
	for _, c := range batch {
		if err := r.resealMailbox(ctx, c.id, c.org); err != nil {
			if ctx.Err() != nil {
				return uuid.Nil, resealed, failed, ctx.Err()
			}
			log.Warn().Err(err).Str("email_account_id", c.id.String()).
				Msg("mailbox credentials: could not reseal a mailbox's stored credentials; retrying next pass")
			failed++
			continue
		}
		resealed++
	}
	if len(batch) < limit {
		return uuid.Nil, resealed, failed, nil
	}
	return batch[len(batch)-1].id, resealed, failed, nil
}

// resealMailbox rewrites one mailbox's credentials in the configured format, holding the rows so a concurrent refresh waits.
func (r *emailRepository) resealMailbox(ctx context.Context, id uuid.UUID, orgID *uuid.UUID) error {
	// The key is resolved before any row is locked, so a KMS lookup never holds them.
	var c *cipher.Cipher
	if orgID != nil && (r.Creds.SealsForOrganizations() || r.Creds.Binding == mailcred.BindingOn || r.Creds.Binding == mailcred.BindingUnbind) {
		var err error
		// Under instance sealing only a value already on the organization key needs it, and that value then fails on its own.
		if c, err = r.Creds.Cipher(ctx, *orgID); err != nil && r.Creds.SealsForOrganizations() {
			return err
		}
	}
	tx, err := r.DB.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	// OAuth before SMTP/IMAP, the order ConvertGoogleToAppPassword takes them in.
	var tokens [2]string
	err = tx.QueryRow(ctx, `SELECT access_token, refresh_token FROM email_accounts_oauth WHERE email_account_id = $1 FOR UPDATE`, id).
		Scan(&tokens[0], &tokens[1])
	switch {
	case errors.Is(err, pgx.ErrNoRows):
	case err != nil:
		return err
	default:
		if out, changed, err := r.resealValues(ctx, id, orgID, c, mailcred.OAuthFields, tokens[:], true); err != nil {
			return err
		} else if changed {
			if _, err := tx.Exec(ctx, `UPDATE email_accounts_oauth SET access_token = $2, refresh_token = $3 WHERE email_account_id = $1`,
				id, out[0], out[1]); err != nil {
				return err
			}
		}
	}

	var smtp [6]string
	err = tx.QueryRow(ctx, `SELECT smtp_host, smtp_user, smtp_password, imap_host, imap_user, imap_password
		FROM email_accounts_smtp_imap WHERE email_account_id = $1 FOR UPDATE`, id).
		Scan(&smtp[0], &smtp[1], &smtp[2], &smtp[3], &smtp[4], &smtp[5])
	switch {
	case errors.Is(err, pgx.ErrNoRows):
	case err != nil:
		return err
	default:
		if out, changed, err := r.resealValues(ctx, id, orgID, c, mailcred.SMTPIMAPFields, smtp[:], false); err != nil {
			return err
		} else if changed {
			if _, err := tx.Exec(ctx, `UPDATE email_accounts_smtp_imap
				SET smtp_host = $2, smtp_user = $3, smtp_password = $4, imap_host = $5, imap_user = $6, imap_password = $7
				WHERE email_account_id = $1`, id, out[0], out[1], out[2], out[3], out[4], out[5]); err != nil {
				return err
			}
		}
	}

	return tx.Commit(ctx)
}

// resealValues reseals each value for the field at its position and reports whether any changed.
func (r *emailRepository) resealValues(ctx context.Context, id uuid.UUID, orgID *uuid.UUID, c *cipher.Cipher, fields []mailcred.Field, stored []string, legacyPlaintext bool) ([]string, bool, error) {
	out := make([]string, len(stored))
	changed := false
	for i, v := range stored {
		sealed, rewritten, err := r.Creds.Reseal(ctx, orgID, c, mailcred.Slot{Mailbox: id, Field: fields[i]}, v, legacyPlaintext)
		if err != nil {
			return nil, false, err
		}
		out[i] = sealed
		changed = changed || rewritten
	}
	return out, changed, nil
}
