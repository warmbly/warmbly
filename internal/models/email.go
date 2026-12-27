package models

import (
	"net"
	"net/mail"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/pkg/mailhost"
	"golang.org/x/oauth2"
)

type InboxProvider string

const (
	InboxProviderGoogle   InboxProvider = "gmail"
	InboxProviderOutlook  InboxProvider = "outlook"
	InboxProviderSMTPIMAP InboxProvider = "smtp_imap"
)

// How a mailbox signs in, mirroring the email_accounts.auth_method CHECK.
const (
	MailAuthPassword    = "password"
	MailAuthAppPassword = "app_password"
	MailAuthOAuth       = "oauth"
	MailAuthDelegated   = "delegated"
)

// Sending-domain authentication states, mirroring the email_accounts.auth_state
// CHECK constraint. "unknown" is deliberately distinct from "failing": it means
// not checked yet or the DNS lookup could not complete, and never gates.
const (
	AuthStateUnknown = "unknown"
	AuthStatePassing = "passing"
	AuthStateFailing = "failing"
)

type Email struct {
	TransportGeneration uuid.UUID  `json:"-"`
	ID                  uuid.UUID  `json:"id"`
	UserID              string     `json:"user_id"`
	OrganizationID      *uuid.UUID `json:"organization_id,omitempty"`
	WorkerID            *uuid.UUID `json:"worker_id"`
	Email               string     `json:"email"`

	Name           string `json:"name"`
	SignaturePlain string `json:"signature_plain"`
	SignatureHTML  string `json:"signature_html"`
	SignatureSync  bool   `json:"signature_sync"`
	SignatureCode  bool   `json:"signature_code"`

	// SendAsEmail is the verified provider alias this mailbox sends from.
	// Empty, which is every mailbox until someone picks one, means the
	// mailbox's own address. The alias list itself is not carried here: it is
	// read through the identity endpoint, like sync state and behaviour.
	SendAsEmail string `json:"send_as_email"`

	Provider string `json:"provider"`
	Status   string `json:"status"`

	// MailHost is who hosts the mailbox (google_workspace, microsoft365, ...)
	// and AuthMethod how it signs in; both "" until known. See mailhost.Host.
	MailHost   string `json:"mail_host"`
	AuthMethod string `json:"auth_method"`
	// DomainGrantID is the administrator's grant a delegated mailbox connects through.
	DomainGrantID *uuid.UUID `json:"domain_grant_id,omitempty"`
	// VendorConnectionID and Vendor name the inbox vendor account a mailbox was imported from.
	VendorConnectionID *uuid.UUID `json:"vendor_connection_id,omitempty"`
	Vendor             string     `json:"vendor,omitempty"`
	// Purchased is a mailbox bought in the store; the dashboard shows it as such.
	Purchased bool `json:"purchased,omitempty"`
	// PurchaseCancelledAt is when a purchased mailbox's subscription ended; nil while it is live.
	PurchaseCancelledAt *time.Time `json:"purchase_cancelled_at,omitempty"`
	// AvatarURL is the mailbox's own profile photo, empty when its provider or vendor has none we can read.
	AvatarURL string `json:"avatar_url"`

	LastSyncedAt time.Time `json:"last_synced_at"`
	LastID       *int64    `json:"last_id"`

	CampaignLimit         int                    `json:"campaign_limit"`
	TestMode              *TestParticipationMode `json:"test_mode"`
	TestSendEnabled       bool                   `json:"test_send_enabled"`
	TestReceiveEnabled    bool                   `json:"test_receive_enabled"`
	SharedDailyLimit      *int                   `json:"shared_daily_limit"`
	RollingRecipientLimit *int                   `json:"rolling_recipient_limit"`
	MinWaitTime           int                    `json:"min_wait_time"`
	ReplyTo               string                 `json:"reply_to"`

	TrackingDomain           string     `json:"tracking_domain"`
	TrackingDomainVerified   bool       `json:"tracking_domain_verified"`
	TrackingDomainVerifiedAt *time.Time `json:"tracking_domain_verified_at"`

	// TrackDirectMail opts this mailbox's hand-written unibox sends into the
	// open/click tracking campaign mail already gets. Off by default: a pixel
	// in a one-to-one reply is the operator's call, not ours.
	TrackDirectMail bool `json:"track_direct_mail"`

	// Sending-domain authentication (SPF/DKIM/DMARC), refreshed by the
	// background auth-check sweep. AuthState is "unknown" until checked (or
	// when a DNS lookup failed transiently), distinct from a real "failing".
	// A sustained "failing" gates cold sending and warmup; see
	// DomainAuthBlocked for when that becomes enforceable.
	//
	// AuthDKIM is a positive-only signal: true means a key was found at a
	// probed selector, false means none answered. Selectors are not
	// discoverable from DNS, so false is "unverified" and must never be
	// presented as a missing record.
	AuthState       string     `json:"auth_state"`
	AuthSPF         bool       `json:"auth_spf"`
	AuthDKIM        bool       `json:"auth_dkim"`
	AuthDMARC       bool       `json:"auth_dmarc"`
	AuthDMARCPolicy string     `json:"auth_dmarc_policy,omitempty"`
	AuthReason      string     `json:"auth_reason,omitempty"`
	AuthCheckedAt   *time.Time `json:"auth_checked_at,omitempty"`
	// AuthFailingSince is when the domain entered "failing". The grace window
	// runs from here, so a resolver hiccup or a record broken minutes ago
	// cannot stop sending immediately.
	AuthFailingSince *time.Time `json:"auth_failing_since,omitempty"`

	Warmup          *time.Time `json:"warmup"`
	WarmupPausedAt  *time.Time `json:"warmup_paused_at"`
	WarmupBase      int        `json:"warmup_base"`
	WarmupMax       int        `json:"warmup_max"`
	WarmupIncrease  int        `json:"warmup_increase"`
	WarmupReplyRate int        `json:"warmup_reply_rate"`
	WarmupTag       string     `json:"warmup_tag"`
	WarmupPoolType  string     `json:"warmup_pool_type"`
	// WarmupTopAdmittedAt is when the mailbox took a Premium pool slot; nil when it holds none.
	WarmupTopAdmittedAt *time.Time `json:"premium_pool_admitted_at,omitempty"`
	// WarmupTopPreference is the owner's say over the slot: auto, prefer or never.
	WarmupTopPreference string `json:"premium_pool_preference"`
	// WarmupTier is the pool the mailbox warms in, as customers name it.
	WarmupTier      WarmupTier `json:"warmup_tier,omitempty"`
	WarmupStartTime string     `json:"warmup_start_time"`
	WarmupEndTime   string     `json:"warmup_end_time"`
	WarmupDays      int        `json:"warmup_days"`
	// WarmupVolumeMode is resolved on read, never empty from a full mailbox read.
	WarmupVolumeMode WarmupVolumeMode `json:"warmup_volume_mode"`

	// WarmupPlacement and WarmupFolder decide where warmup mail ends up in the
	// customer's real mail client: see WarmupFiling. An empty WarmupFolder
	// means the instance default rather than "no folder".
	WarmupPlacement string `json:"warmup_placement"`
	WarmupFolder    string `json:"warmup_folder"`
	// WarmupRetentionDays is how long warmup mail stays in this mailbox before
	// the platform deletes it. Zero means the instance setting: see
	// WarmupMailRetentionDays.
	WarmupRetentionDays int `json:"warmup_retention_days"`

	Timezone string `json:"timezone"`
	// OrgTimezone is the workspace timezone, read alongside the row so
	// ClockTimezone needs no second query. Not part of the mailbox's API shape.
	OrgTimezone string `json:"-"`

	// SaveToSent applies to SMTP/IMAP mailboxes only: after a send, the worker
	// APPENDs a copy to the mailbox's Sent folder. Gmail and Outlook file their
	// own copy, so the flag is ignored for them.
	SaveToSent bool `json:"save_to_sent"`

	// RelayFolderMoves makes Archive, Delete and Move to inbox in the unibox
	// move the message in the mailbox too. On by default.
	RelayFolderMoves bool `json:"relay_folder_moves"`

	// ExternalWarmup is the owner saying another service warms this mailbox; only the Advisor reads it.
	ExternalWarmup bool `json:"external_warmup"`

	Tags []string `json:"tags"`

	CreatedAt time.Time `json:"created_at"`
	UpdatedAt time.Time `json:"updated_at"`
}

// IsWarmingActive reports whether the mailbox is actively warming up: warmup
// has been enabled (anchor set) and is not currently paused. The scheduler,
// task runner, and analytics all key off this rather than the raw Warmup
// pointer so a paused mailbox is treated as "not sending normal warmup" while
// still preserving its ramp progress.
// ClockTimezone is the zone the mailbox's own hours (warmup window, sending
// behaviour workday, business-hours band) are read in: its own timezone, else
// the workspace's. Empty means UTC. Campaign windows are not read here; a
// mailbox with no timezone of its own follows the campaign's window.
func (e *Email) ClockTimezone() string {
	if e.Timezone != "" {
		return e.Timezone
	}
	return e.OrgTimezone
}

func (e *Email) IsWarmingActive() bool {
	return e.Warmup != nil && e.WarmupPausedAt == nil
}

// ConsumerMailbox reports a free Gmail or Outlook.com account, which starts with
// far less sender trust than a Google Workspace or Microsoft 365 mailbox.
func (e *Email) ConsumerMailbox() bool {
	return e != nil && ConsumerMailboxHost(e.MailHost, e.Provider, e.Email)
}

// WarmupVolumeMode is who decides a mailbox's warmup volume.
type WarmupVolumeMode string

const (
	// WarmupVolumeAuto runs the recommended ramp and yields send slots to live campaigns.
	WarmupVolumeAuto WarmupVolumeMode = "auto"
	// WarmupVolumeManual follows the mailbox's own ramp numbers, campaign or not.
	WarmupVolumeManual WarmupVolumeMode = "manual"
)

// Valid reports whether m is a mode a client may set.
func (m WarmupVolumeMode) Valid() bool {
	return m == WarmupVolumeAuto || m == WarmupVolumeManual
}

// WarmupAuto reports whether Warmbly manages this mailbox's warmup volume.
func (e *Email) WarmupAuto() bool {
	return e != nil && e.WarmupVolumeMode == WarmupVolumeAuto
}

// RecommendedWarmupRamp is the start, daily increase and ceiling Automatic
// mode runs a mailbox on. A free Gmail or Outlook.com account tops out lower.
func (e *Email) RecommendedWarmupRamp() (base, increase, ceiling int) {
	ceiling = config.WarmupMaxDefault
	if e.ConsumerMailbox() {
		ceiling = config.ConsumerWarmupMaxDefault
	}
	return config.WarmupBaseDefault, config.WarmupIncreaseDefault, ceiling
}

// ConsumerMailboxHost is ConsumerMailbox for a mailbox not yet stored.
func ConsumerMailboxHost(mailHost, provider, address string) bool {
	h := mailhost.ForMailbox(mailHost, provider, address)
	return h == mailhost.Gmail || h == mailhost.Outlook
}

// NewMailboxVolume is a new mailbox's starting cold cap, minimum gap and warmup
// ceiling. A free Gmail or Outlook.com account starts lower.
func NewMailboxVolume(mailHost, provider, address string) (campaignLimit, minWait, warmupMax int) {
	if ConsumerMailboxHost(mailHost, provider, address) {
		return config.ConsumerCampaignLimitDefault, config.ConsumerMinWaitTimeDefault, config.ConsumerWarmupMaxDefault
	}
	return config.CampaignLimitDefault, config.MinWaitTimeDefault, config.WarmupMaxDefault
}

// DomainAuthBlocked reports whether this mailbox's sending domain has been
// failing authentication long enough to stop cold sends and warmup sends.
// Only a sustained "failing" gates: "unknown", an unstamped clock, and
// anything inside the grace window all pass through.
func (e *Email) DomainAuthBlocked(now time.Time, grace time.Duration) bool {
	if e.AuthState != AuthStateFailing || e.AuthFailingSince == nil {
		return false
	}
	return !now.Before(e.AuthFailingSince.Add(grace))
}

// IsWarmupPaused reports whether warmup is enabled but paused. A paused
// mailbox keeps its ramp progress (the anchor is shifted forward on resume).
func (e *Email) IsWarmupPaused() bool {
	return e.Warmup != nil && e.WarmupPausedAt != nil
}

// Where warmup mail is filed in the customer's own mail client. The platform
// hides warmup from the unibox on its own; these decide what the mailbox owner
// sees in Gmail, Outlook or their IMAP client.
const (
	// WarmupPlacementFolder moves warmup mail out of the inbox (and out of
	// Sent, where the provider filed our own copy) into one named folder.
	WarmupPlacementFolder = "folder"
	// WarmupPlacementInbox leaves warmup mail where the provider put it. Mail
	// that landed in spam is still rescued into the inbox.
	WarmupPlacementInbox = "inbox"
	// WarmupPlacementArchive takes warmup mail out of the inbox without giving
	// it a folder of its own: the provider's archive.
	WarmupPlacementArchive = "archive"
)

// ValidWarmupPlacement reports whether p is one of the placement modes.
func ValidWarmupPlacement(p string) bool {
	switch p {
	case WarmupPlacementFolder, WarmupPlacementInbox, WarmupPlacementArchive:
		return true
	}
	return false
}

// WarmupFiling resolves where this mailbox's warmup mail belongs: the placement
// mode, and the folder name to use when that mode is "folder". A row written
// before the columns existed carries neither, and filing into the default
// folder is the behaviour every mailbox already had.
func (e *Email) WarmupFiling() (placement, folder string) {
	placement = e.WarmupPlacement
	if !ValidWarmupPlacement(placement) {
		placement = WarmupPlacementFolder
	}
	folder = strings.TrimSpace(e.WarmupFolder)
	if folder == "" {
		folder = config.WarmupFolderDefault
	}
	return placement, folder
}

// ValidWarmupRetentionDays reports whether d is an accepted per-mailbox
// window: zero for the instance setting, or a number of days inside the band.
func ValidWarmupRetentionDays(d int) bool {
	return d == 0 || (d >= config.WarmupMailRetentionDaysMin && d <= config.RetentionDaysMax)
}

// WarmupMailRetentionDays resolves how long this mailbox keeps warmup mail:
// its own window when it set one, otherwise the instance's. A row written
// before the column existed carries zero and follows the instance, which is
// what every mailbox did when the window was not a choice.
func (e *Email) WarmupMailRetentionDays(instanceDays int) int {
	if ValidWarmupRetentionDays(e.WarmupRetentionDays) && e.WarmupRetentionDays != 0 {
		return e.WarmupRetentionDays
	}
	if instanceDays < config.WarmupMailRetentionDaysMin {
		return config.WarmupMailRetentionDaysDefault
	}
	return instanceDays
}

// SendFrom is the address this mailbox's mail is actually From. A verified
// alias when one was chosen, the mailbox address otherwise.
func (e *Email) SendFrom() string {
	if s := strings.TrimSpace(e.SendAsEmail); s != "" {
		return s
	}
	return e.Email
}

// ReplyToHeader is the Reply-To a campaign or unibox send carries: the
// configured reply-to as a bare address, empty when unset, unparseable or the
// address the mail is already From.
func (e *Email) ReplyToHeader() string {
	raw := strings.TrimSpace(e.ReplyTo)
	if raw == "" || strings.ContainsAny(raw, "\r\n") {
		return ""
	}
	addr, err := mail.ParseAddress(raw)
	if err != nil || addr.Address == "" {
		return ""
	}
	if strings.EqualFold(addr.Address, e.Email) || strings.EqualFold(addr.Address, e.SendFrom()) {
		return ""
	}
	return addr.Address
}

// ReceivesAt reports whether address, as a send's Reply-To named it, reaches
// this mailbox.
func (e *Email) ReceivesAt(address string) bool {
	address = strings.TrimSpace(address)
	if address == "" {
		return false
	}
	return strings.EqualFold(address, strings.TrimSpace(e.Email)) || strings.EqualFold(address, strings.TrimSpace(e.SendFrom()))
}

// SendAsIdentity is one address the provider has verified this mailbox to send
// as, as the provider last reported it. Primary is the mailbox's own address;
// Default is the one the provider composes from by default, which Warmbly
// reports but does not follow: which alias Warmbly sends from is the
// workspace's choice and lives in Email.SendAsEmail.
type SendAsIdentity struct {
	Email     string `json:"email"`
	Name      string `json:"name"`
	IsPrimary bool   `json:"is_primary"`
	IsDefault bool   `json:"is_default"`
	// Verified reports that the provider finished verifying the address.
	// Sending as an unverified alias is refused by the provider, so these are
	// offered but never selectable.
	Verified bool `json:"verified"`
}

// Signature provenance, mirroring the email_accounts.signature_source CHECK.
// Unrelated to SignatureSync, which decides whether the signature is appended
// to outgoing mail.
const (
	// SignatureSourceManual: written in Warmbly.
	SignatureSourceManual = "manual"
	// SignatureSourceProvider: imported from the mailbox provider.
	SignatureSourceProvider = "provider"
)

// SendIdentity is the mailbox's sending identity as the dashboard reads it:
// which addresses the provider will let it send as, which one is in use, and
// where the stored signature came from.
type SendIdentity struct {
	// Supported reports whether the provider can be asked at all. Only Gmail
	// exposes send-as identities and a stored signature; an Outlook or
	// SMTP/IMAP mailbox answers with Supported false and an empty list rather
	// than an error, so the dashboard can say so instead of failing.
	Supported bool   `json:"supported"`
	Provider  string `json:"provider"`
	// MailboxEmail is the address the mailbox authenticates as, which is
	// always a legal sender and is what an empty SendAsEmail means.
	MailboxEmail string           `json:"mailbox_email"`
	SendAsEmail  string           `json:"send_as_email"`
	Identities   []SendAsIdentity `json:"identities"`
	SyncedAt     *time.Time       `json:"synced_at,omitempty"`

	SignatureSource     string     `json:"signature_source"`
	SignatureImportedAt *time.Time `json:"signature_imported_at,omitempty"`
}

// EventWorkerMailboxIdentity asks a worker to read one mailbox's sending
// identity from its provider and answer on the process channel.
//
// The worker is the only side that talks to a customer's mailbox: it holds the
// credential, and the address the provider sees for a mailbox has to stay the
// one it always sees, or the provider answers with a sign-in challenge.
type EventWorkerMailboxIdentity struct {
	EmailID uuid.UUID `json:"email_id" avro:"email_id"`
	// ProcessID names the reply channel, like a credential validation.
	ProcessID uuid.UUID `json:"process_id" avro:"process_id"`
	// WantSignature asks for the signature too. Off for a plain address
	// refresh, which is the common press.
	WantSignature bool `json:"want_signature" avro:"want_signature"`
	// SignatureFor is the address whose signature is wanted: the alias the
	// mailbox sends as, so it signs off as that alias. Empty takes the
	// provider's default identity.
	SignatureFor string `json:"signature_for,omitempty" avro:"signature_for"`
}

// MailboxIdentityResult is the worker's answer, published to the process
// channel. Everything the control plane stores comes from here; nothing about
// the provider call itself crosses back.
type MailboxIdentityResult struct {
	OK bool `json:"ok"`
	// Error is a short reason when OK is false, for the log and for the
	// message the customer sees.
	Error      string           `json:"error,omitempty"`
	Identities []SendAsIdentity `json:"identities,omitempty"`
	// SignatureHTML is empty both when none was asked for and when the
	// provider holds none, which are the same thing to the caller: nothing to
	// import, so nothing is overwritten.
	SignatureHTML string `json:"signature_html,omitempty"`
}

// ImportedSignature is a signature read from the provider, ready to store.
type ImportedSignature struct {
	HTML  string
	Plain string
}

// EmailAuthTarget is a mailbox due for a sending-domain authentication check,
// returned to the background sweep. Auth is a per-domain property, so the sweep
// dedupes these by the domain part of Email before running DNS lookups.
type EmailAuthTarget struct {
	ID    uuid.UUID
	Email string
}

// TrackingDomainTarget is a mailbox with a custom tracking domain that is due
// to be re-resolved. DNS is not static: a domain verified once and never
// re-checked keeps routing links long after its record changed, and a domain
// that failed to verify has no other way back once it propagates.
type TrackingDomainTarget struct {
	ID             uuid.UUID
	OrganizationID uuid.UUID
	Domain         string
	Verified       bool
}

// EmailAuthTransition is a mailbox that just entered the failing state, so the
// grace clock started on this pass. The sweep notifies its organization once
// per transition; a domain that stays failing reports nothing on later passes
// because auth_failing_since is preserved, which is the whole dedupe.
type EmailAuthTransition struct {
	ID             uuid.UUID
	Email          string
	OrganizationID *uuid.UUID
}

// Mail connection security modes. Storing the mode explicitly is what lets a
// mailbox live on any port: inferring it from the port only ever worked for
// 465/587/993/143.
const (
	// MailSecurityTLS is implicit TLS: the server speaks TLS from the first
	// byte. SMTP 465 (SMTPS), IMAP 993 (IMAPS).
	MailSecurityTLS = "tls"
	// MailSecurityStartTLS is a plaintext greeting upgraded in-band with
	// STARTTLS. SMTP 587/25/2525, IMAP 143.
	MailSecurityStartTLS = "starttls"
	// MailSecurityNone is no encryption at all, and is only ever legal
	// against a loopback host (see LoopbackMailHost). It exists for the
	// local relays that speak no TLS because they never listen on a network
	// interface: Proton Bridge on 127.0.0.1:1143/1025, a Dovecot sharing a
	// host with its worker, a Mailpit-style sink. The credentials never
	// reach a wire, which is the whole reason this is allowed; anywhere
	// else it is refused, in validation and again at dial time.
	MailSecurityNone = "none"
)

// ValidMailSecurity reports whether s is a known security mode. It does not
// say whether the mode is legal for a given host: MailSecurityNone also has
// to pass LoopbackMailHost, which is the caller's job.
func ValidMailSecurity(s string) bool {
	return s == MailSecurityTLS || s == MailSecurityStartTLS || s == MailSecurityNone
}

// LoopbackMailHost reports whether host addresses this machine, the only
// place MailSecurityNone is allowed.
//
// Literals only, deliberately: a name that resolves to 127.0.0.1 today can
// resolve elsewhere at dial time, so accepting one here would be a check the
// network could walk out from under. The dialer verifies the peer it actually
// got as well, which is what closes that gap for good.
func LoopbackMailHost(host string) bool {
	host = NormalizeMailHost(host)
	if strings.EqualFold(host, "localhost") {
		return true
	}
	if ip := net.ParseIP(host); ip != nil {
		return ip.IsLoopback()
	}
	return false
}

// NormalizeMailHost is a stored host as the dialer and the TLS layer want it:
// trimmed, and without the brackets a bare IPv6 literal is usually pasted
// with. Brackets belong to the host:port form, not to the host, and carrying
// them into tls.Config.ServerName would fail verification against an address
// that is otherwise correct.
func NormalizeMailHost(host string) string {
	host = strings.TrimSpace(host)
	if strings.HasPrefix(host, "[") && strings.HasSuffix(host, "]") {
		return host[1 : len(host)-1]
	}
	return host
}

// CleartextMailAllowed is the whole rule for MailSecurityNone in one place:
// the host is this machine, and this deployment runs its workers on the
// operator's own machine.
//
// Every place that opens a socket asks it, not just the connect form, because
// credentials reach a worker by more than the form. An organization archive
// exported from a self-hosted instance carries its mailboxes, so an import
// could otherwise hand a hosted worker a mailbox that dials its own loopback
// in the clear. The dialer additionally checks the peer it actually got,
// which is the half no hostname can promise.
func CleartextMailAllowed(host string) bool {
	return config.SelfHosted() && LoopbackMailHost(host)
}

// MailDialAddress builds the address to dial a mailbox leg on.
//
// net.JoinHostPort, not fmt.Sprintf: an IPv6 literal needs brackets in a
// host:port string, so "::1" on 1143 has to become "[::1]:1143". Without them
// the address reads as the host "::1:1143" with no port at all, and every
// dial to a mailbox on an IPv6 address fails looking like a dead server.
func MailDialAddress(host string, port int) string {
	return net.JoinHostPort(NormalizeMailHost(host), strconv.Itoa(port))
}

// ResolveSMTPSecurity returns the security mode to dial SMTP with: the stored
// choice when it is set, otherwise the conventional default for the port. The
// fallback keeps mailboxes connected across the rollout, when the stored value
// is empty and events from older workers carry no mode at all.
//
// MailSecurityNone is never inferred, only obeyed: dropping encryption is
// always an explicit choice, never something a port number decides.
func ResolveSMTPSecurity(security string, port int) string {
	if ValidMailSecurity(security) {
		return security
	}
	if port == 465 {
		return MailSecurityTLS
	}
	return MailSecurityStartTLS
}

// ResolveIMAPSecurity is ResolveSMTPSecurity for IMAP, where implicit TLS is
// the norm (993) and 143 is the STARTTLS port. Like the SMTP resolver it
// never infers MailSecurityNone.
func ResolveIMAPSecurity(security string, port int) string {
	if ValidMailSecurity(security) {
		return security
	}
	if port == 143 {
		return MailSecurityStartTLS
	}
	return MailSecurityTLS
}

type Service struct {
	Username string `json:"username" avro:"username"`
	Password string `json:"password" avro:"password"`
	Host     string `json:"host" avro:"host"`
	Port     int    `json:"port" avro:"port"`
	// Security is the connection mode (see MailSecurity*). Empty means "infer
	// from the port", which is how rows and events written before the field
	// existed behave.
	Security string `json:"security,omitempty" avro:"security"`
	// TLSUnverified is the owner's recorded choice to trust this server on its
	// pinned certificate (TLSPin) instead of a certificate authority.
	TLSUnverified bool `json:"tls_unverified,omitempty" avro:"tls_unverified"`
	// TLSPin is the confirmed SHA-256 of the leaf's SubjectPublicKeyInfo,
	// lowercase hex. Only read when TLSUnverified is set.
	TLSPin string `json:"tls_pin,omitempty" avro:"tls_pin"`
	// Observed is the certificate the last connection check saw. Never stored or sent.
	Observed *MailCertificate `json:"-" avro:"-"`
}

// MailCertificate describes the certificate a mail server presented.
type MailCertificate struct {
	// Fingerprint is the SHA-256 of the leaf's SubjectPublicKeyInfo, lowercase hex.
	Fingerprint string `json:"fingerprint"`
	Subject     string `json:"subject,omitempty"`
	Issuer      string `json:"issuer,omitempty"`
	// NotAfter is the expiry, RFC 3339.
	NotAfter   string `json:"not_after,omitempty"`
	SelfSigned bool   `json:"self_signed,omitempty"`
	// Trusted is set when the chain also passes CA and host name verification.
	Trusted bool `json:"trusted,omitempty"`
}

// MailboxServerCertificate is one server's certificate policy on a mailbox.
type MailboxServerCertificate struct {
	Host          string `json:"host"`
	Port          int    `json:"port"`
	TLSUnverified bool   `json:"tls_unverified"`
	TLSPin        string `json:"tls_pin,omitempty"`
	// Observed is what the server presented on a check; absent on a plain read.
	Observed *MailCertificate `json:"observed,omitempty"`
}

// MailboxCertificates is an SMTP/IMAP mailbox's certificate policy per server.
type MailboxCertificates struct {
	SMTP MailboxServerCertificate `json:"smtp"`
	IMAP MailboxServerCertificate `json:"imap"`
}

// ConfirmMailboxCertificates names the fingerprints the owner confirmed, one
// per server that is trusted on a pin.
type ConfirmMailboxCertificates struct {
	SMTPPin string `json:"smtp_pin"`
	IMAPPin string `json:"imap_pin"`
}

// NormalizeTLSPin returns a certificate pin as 64 lowercase hex characters, or
// "" when it is not a SHA-256 fingerprint. A "sha256:" prefix and colon, space
// or dash separators are accepted.
func NormalizeTLSPin(pin string) string {
	pin = strings.TrimSpace(pin)
	if len(pin) > 7 && strings.EqualFold(pin[:7], "sha256:") {
		pin = pin[7:]
	}
	pin = strings.ToLower(strings.NewReplacer(":", "", " ", "", "-", "").Replace(pin))
	if len(pin) != 64 {
		return ""
	}
	for _, c := range pin {
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
			return ""
		}
	}
	return pin
}

// StoredTLSPin is the pin to persist for a server: only one whose owner opted
// out of CA verification carries a pin.
func (s *Service) StoredTLSPin() *string {
	if s == nil || !s.TLSUnverified {
		return nil
	}
	pin := NormalizeTLSPin(s.TLSPin)
	if pin == "" {
		return nil
	}
	return &pin
}

type Oauth2Service struct {
	Host  string             `json:"host"`
	Port  int                `json:"port"`
	Token oauth2.TokenSource `json:"token"`
}

type SmtpImap struct {
	SMTP *Service `json:"smtp" avro:"smtp"`
	IMAP *Service `json:"imap" avro:"imap"`
}

type Oauth2SmtpImap struct {
	SMTP *Oauth2Service `json:"smtp"`
	IMAP *Oauth2Service `json:"imap"`
}

type NewOauthAccount struct {
	WarmupDays             int       `json:"-"`
	ID                     uuid.UUID `json:"-"`
	OrganizationID         *uuid.UUID
	DisableSendingBehavior bool `json:"-"`
	// Allowance, when set, is enforced again inside the insert transaction
	// under the organization's mailbox lock, so concurrent connects cannot
	// both take the last slot.
	Allowance    *MailboxAllowance
	Provider     InboxProvider
	Name         string
	Email        string
	AccessToken  string
	RefreshToken string
	ExpiresAt    time.Time
	// MailHost is stored as given; "" when unknown.
	MailHost string
	// GrantedScopes is what the provider says it granted; nil when it did not say.
	GrantedScopes []string
	// OAuthAppID is the workspace client that issued the grant; nil is this deployment's own.
	OAuthAppID *uuid.UUID
}

// GoogleFullMailScope is the Google consent that lets a token sign in over IMAP.
const GoogleFullMailScope = "https://mail.google.com/"

// FullMailAccess reads recorded scopes for GoogleFullMailScope; nil when none were recorded.
func FullMailAccess(scopes []string) *bool {
	if scopes == nil {
		return nil
	}
	has := slices.Contains(scopes, GoogleFullMailScope)
	return &has
}

// NewDelegatedAccount is a Gmail or Outlook mailbox reached through an
// administrator's grant: no credential is stored, tokens are minted per use.
type NewDelegatedAccount struct {
	OrganizationID *uuid.UUID
	Allowance      *MailboxAllowance
	Provider       InboxProvider
	Name           string
	Email          string
	MailHost       string
	GrantID        uuid.UUID
	SkipExisting   bool
	ImportClaim    *MailboxImportClaim `json:"-"`
	GraphKit       *GraphKitImportRow
	// Subject is who tokens are minted for: the address (Google) or the Graph user id (Microsoft).
	Subject string
	// Purchased: see NewSMTPIMAPAccount.
	Purchased bool
}

// DelegatedMailbox is what minting a token for a delegated mailbox needs.
type DelegatedMailbox struct {
	GraphKitConnectionID uuid.UUID
	AccountID            uuid.UUID
	OrganizationID       uuid.UUID
	Provider             InboxProvider
	Email                string
	GrantID              uuid.UUID
	Subject              string
	Status               string
}

// EmailRef is the little of a mailbox a duplicate check needs.
type EmailRef struct {
	ID                 uuid.UUID  `json:"id"`
	VendorConnectionID *uuid.UUID `json:"-"`
	Provider           string     `json:"provider"`
	Status             string     `json:"status"`
	AuthMethod         string     `json:"auth_method"`
	// Managed is a mailbox whose tokens Warmbly Cloud holds.
	Managed bool `json:"managed"`
}

// GoogleSwitchable is a Google mailbox on its own sign-in or on a grant, which another credential can take over in place.
func (r EmailRef) GoogleSwitchable() bool {
	switch r.AuthMethod {
	case MailAuthOAuth, MailAuthDelegated:
		return InboxProvider(r.Provider) == InboxProviderGoogle && !r.Managed
	}
	return false
}

// Movable is a per-mailbox sign-in an administrator's grant for provider can take over in place.
func (r EmailRef) Movable(provider InboxProvider) bool {
	return InboxProvider(r.Provider) == provider && r.AuthMethod == MailAuthOAuth && !r.Managed
}

type NewSMTPIMAPAccount struct {
	ImportClaim            *MailboxImportClaim `json:"-"`
	WarmupDays             int                 `json:"-"`
	OrganizationID         *uuid.UUID
	DisableSendingBehavior bool `json:"-"`
	// Purchased is a mailbox bought in the store: it is billed per mailbox, so the plan's mailbox allowance does not bound it.
	Purchased bool `json:"-"`
	// Allowance: see NewOauthAccount.
	Allowance *MailboxAllowance
	Name      string
	Email     string
	SMTP      *Service
	IMAP      *Service
	// MailHost and AuthMethod are stored as given; "" when the caller did not detect them.
	MailHost   string
	AuthMethod string
}

// EmailOnboardingState is stored in Redis for the lifetime of an OAuth round trip.
type EmailOnboardingState struct {
	WarmupDays     int        `json:"warmup_days,omitempty"`
	UserID         string     `json:"user_id"`
	OrganizationID *uuid.UUID `json:"organization_id,omitempty"`
	Provider       string     `json:"provider"`
	Nonce          string     `json:"nonce"`
	// ReturnOrigin binds the callback to the allowlisted dashboard that started it.
	ReturnOrigin string `json:"return_origin,omitempty"`
	// EmailAccountID marks a re-authorization round trip: the finish leg
	// renews this mailbox's tokens instead of connecting a new one.
	EmailAccountID *uuid.UUID `json:"email_account_id,omitempty"`
	// CodeVerifier is the PKCE verifier for this round trip. It stays here,
	// server-side, and is never sent to the browser: the point of PKCE is that
	// only the party that started the flow can finish it, so an authorization
	// code intercepted anywhere between the provider and this backend is not
	// redeemable. A state without one is refused.
	CodeVerifier string `json:"code_verifier,omitempty"`
	// OAuthAppID is the workspace client the round trip started with; nil is this deployment's own.
	OAuthAppID *uuid.UUID `json:"oauth_app_id,omitempty"`
}

// VendorConsentRequest names the import row, or the existing mailbox, an inbox vendor is asked to sign in for.
type VendorConsentRequest struct {
	OrganizationID uuid.UUID
	UserID         uuid.UUID
	ImportID       uuid.UUID
	Line           int
	ConnectionID   uuid.UUID
	Email          string
	// EmailAccountID re-authorizes this mailbox in place instead of connecting a new one.
	EmailAccountID *uuid.UUID
}

// VendorConsentState is a Google sign-in an inbox vendor completes for one import
// row with no Warmbly session. It lives server-side, single use, under its own key.
type VendorConsentState struct {
	OrganizationID uuid.UUID `json:"organization_id"`
	UserID         uuid.UUID `json:"user_id"`
	ImportID       uuid.UUID `json:"import_id"`
	Line           int       `json:"line"`
	ConnectionID   uuid.UUID `json:"connection_id"`
	// Email is the only mailbox the sign-in may connect.
	Email        string    `json:"email"`
	CodeVerifier string    `json:"code_verifier"`
	ExpiresAt    time.Time `json:"expires_at"`
	// EmailAccountID is the existing mailbox the sign-in renews or converts in place; nil connects a new one.
	EmailAccountID *uuid.UUID `json:"email_account_id,omitempty"`
}

// EmailOnboardingStartResponse is returned from POST /emails/onboarding/oauth/start.
type EmailOnboardingStartResponse struct {
	URL   string `json:"url"`
	State string `json:"state"`
	// AdminConsentURL (Microsoft only) lets an administrator approve sign-in for their whole organization.
	AdminConsentURL string `json:"admin_consent_url,omitempty"`
}

type EmailsResult struct {
	Data       []Email    `json:"data"`
	Pagination Pagination `json:"pagination"`
}

// InboxMailbox is a mailbox as inbox access alone sees it: who it is and what a
// reply needs, with none of its sending, tracking, authentication or warmup settings.
type InboxMailbox struct {
	ID             uuid.UUID `json:"id"`
	Email          string    `json:"email"`
	Name           string    `json:"name"`
	SendAsEmail    string    `json:"send_as_email"`
	ReplyTo        string    `json:"reply_to"`
	SignaturePlain string    `json:"signature_plain"`
	SignatureHTML  string    `json:"signature_html"`
	SignatureSync  bool      `json:"signature_sync"`
	Provider       string    `json:"provider"`
	MailHost       string    `json:"mail_host"`
	AvatarURL      string    `json:"avatar_url"`
	Status         string    `json:"status"`
	Timezone       string    `json:"timezone"`
	Tags           []string  `json:"tags"`
}

// InboxMailboxesResult is a page of mailboxes for a caller with inbox access alone.
type InboxMailboxesResult struct {
	Data       []InboxMailbox `json:"data"`
	Pagination Pagination     `json:"pagination"`
}

// ForInbox reduces the page to what inbox access alone may see.
func (r *EmailsResult) ForInbox() InboxMailboxesResult {
	out := InboxMailboxesResult{Data: make([]InboxMailbox, 0, len(r.Data)), Pagination: r.Pagination}
	for i := range r.Data {
		e := &r.Data[i]
		out.Data = append(out.Data, InboxMailbox{
			ID: e.ID, Email: e.Email, Name: e.Name, SendAsEmail: e.SendAsEmail, ReplyTo: e.ReplyTo,
			SignaturePlain: e.SignaturePlain, SignatureHTML: e.SignatureHTML, SignatureSync: e.SignatureSync,
			Provider: e.Provider, MailHost: e.MailHost, AvatarURL: e.AvatarURL, Status: e.Status,
			Timezone: e.Timezone, Tags: e.Tags,
		})
	}
	return out
}

// TrackingDomainStatus is the state of a custom open/click tracking domain.
// The backend resolves the record on save and on an explicit verify; Verified
// is true once the customer's subdomain points at this install's tracking host.
//
// Everything below Verified is diagnostic. A bare verified flag left the
// customer with a "Pending DNS" badge and nothing to act on, which is what
// issue #173 was.
type TrackingDomainStatus struct {
	TrackingDomain           string     `json:"tracking_domain"`
	TrackingDomainVerified   bool       `json:"tracking_domain_verified"`
	TrackingDomainVerifiedAt *time.Time `json:"tracking_domain_verified_at"`

	// CNAMETarget is the value to put in the CNAME: this install's tracking
	// host (TRACKING_DOMAIN). Empty means the install has no tracking host, so
	// there is nothing to point at and nothing can verify.
	CNAMETarget string `json:"cname_target"`
	// TXTName and TXTValue are the ownership record a new verification needs beside the CNAME.
	TXTName  string `json:"txt_name,omitempty"`
	TXTValue string `json:"txt_value,omitempty"`

	// Status is stable and machine-readable: verified, unset, no_target,
	// not_found, wrong_target, proof_missing, lookup_error, or pending when the value is
	// stored state rather than a fresh lookup.
	Status string `json:"status"`

	// Message explains Status in one sentence and is safe to show as-is.
	Message string `json:"message"`

	// Observed is what DNS actually returned, so a customer can compare it
	// with what they typed.
	Observed string `json:"observed,omitempty"`

	// TrackingHostUnresolvable reports that the record is correct but this
	// install's tracking host has no DNS record of its own, so nothing will be
	// recorded. That is an operator fault, not a customer one.
	TrackingHostUnresolvable bool `json:"tracking_host_unresolvable"`
}

type UpdateEmail struct {
	Name *string `json:"name"`

	SignaturePlain *string `json:"signature_plain"`
	SignatureHTML  *string `json:"signature_html"`
	SignatureSync  *bool   `json:"signature_sync"`
	SignatureCode  *bool   `json:"signature_code"`

	// SendAsEmail picks which verified provider alias the mailbox sends from.
	// An empty string clears it back to the mailbox's own address; anything
	// else has to be an address the provider reported as verified.
	SendAsEmail *string `json:"send_as_email"`

	Status *string `json:"status"` // active, inactive, revoked

	CampaignLimit          *int                    `json:"campaign_limit"`
	TestMode               *TestParticipationMode  `json:"test_mode"`
	TestSendEnabled        *bool                   `json:"test_send_enabled"`
	TestReceiveEnabled     *bool                   `json:"test_receive_enabled"`
	SharedDailyLimit       *int                    `json:"shared_daily_limit"`
	RollingRecipientLimit  *int                    `json:"rolling_recipient_limit"`
	SendRecoveryResolution *SendRecoveryResolution `json:"send_recovery_resolution"`
	MinWaitTime            *int                    `json:"min_wait_time"`
	ReplyTo                *string                 `json:"reply_to"`

	Warmup          *bool   `json:"warmup"`
	WarmupBase      *int    `json:"warmup_base"`
	WarmupMax       *int    `json:"warmup_max"`
	WarmupIncrease  *int    `json:"warmup_increase"`
	WarmupReplyRate *int    `json:"warmup_reply_rate"`
	WarmupTag       *string `json:"warmup_tag"`
	WarmupStartTime *string `json:"warmup_start_time"`
	WarmupEndTime   *string `json:"warmup_end_time"`
	WarmupDays      *int    `json:"warmup_days"`

	// Imports must leave a Cloud schedule intact when the local plan cannot apply.
	RequireLocalSendingPlan bool `json:"-"`

	// WarmupVolumeMode "auto" writes the recommended ramp; "manual" keeps the numbers sent.
	WarmupVolumeMode *WarmupVolumeMode `json:"warmup_volume_mode"`

	// WarmupPlacement is "folder", "inbox" or "archive"; WarmupFolder names the
	// destination for "folder" and is cleared back to the instance default by
	// an empty string.
	WarmupPlacement *string `json:"warmup_placement"`
	WarmupFolder    *string `json:"warmup_folder"`
	// WarmupRetentionDays is how long warmup mail is kept in the mailbox; 0
	// goes back to the instance setting.
	WarmupRetentionDays *int `json:"warmup_retention_days"`

	// Timezone is the mailbox's own IANA zone, which its sending behaviour and
	// business-hours window are evaluated in. Empty means not configured, so
	// only the campaign's window applies.
	Timezone *string `json:"timezone"`

	// SaveToSent controls the Sent folder copy on SMTP/IMAP mailboxes. Turn it
	// off when the submission server files its own copy, or the folder ends up
	// with two of everything.
	SaveToSent *bool `json:"save_to_sent"`

	// RelayFolderMoves turns the unibox's filing relay to the mailbox on or off.
	RelayFolderMoves *bool `json:"relay_folder_moves"`

	// ExternalWarmup marks the mailbox as warmed by another service.
	ExternalWarmup *bool `json:"external_warmup"`

	Tags []string `json:"tags"`
}

// ApplyWarmupVolumeMode keeps the mode and the ramp in agreement: choosing
// Automatic writes the recommended ramp, and changing a ramp number by hand
// switches the mailbox to Manual.
func (u *UpdateEmail) ApplyWarmupVolumeMode(current *Email) {
	if u.WarmupVolumeMode != nil {
		if *u.WarmupVolumeMode == WarmupVolumeAuto {
			base, increase, ceiling := current.RecommendedWarmupRamp()
			u.WarmupBase, u.WarmupIncrease, u.WarmupMax = &base, &increase, &ceiling
		}
		return
	}
	changed := func(v *int, was int) bool { return v != nil && *v != was }
	if changed(u.WarmupBase, current.WarmupBase) || changed(u.WarmupIncrease, current.WarmupIncrease) || changed(u.WarmupMax, current.WarmupMax) {
		manual := WarmupVolumeManual
		u.WarmupVolumeMode = &manual
	}
}

// ChangesWarmupHours reports whether the patch touches anything the parked warmup slot was placed under.
func (u *UpdateEmail) ChangesWarmupHours() bool {
	return u.WarmupStartTime != nil || u.WarmupEndTime != nil || u.WarmupDays != nil || u.Timezone != nil ||
		u.MinWaitTime != nil || u.WarmupBase != nil || u.WarmupMax != nil || u.WarmupIncrease != nil || u.WarmupVolumeMode != nil
}

// ChangesSendingHours reports whether the patch touches anything a parked campaign wakeup was placed under.
func (u *UpdateEmail) ChangesSendingHours() bool {
	return u.Timezone != nil || u.MinWaitTime != nil || u.CampaignLimit != nil || u.SharedDailyLimit != nil ||
		u.RollingRecipientLimit != nil || u.Tags != nil || (u.Status != nil && *u.Status == "active")
}

type SendRecoveryResolution struct {
	MessageID             string     `json:"message_id,omitempty"`
	ProviderMsgID         string     `json:"provider_msg_id,omitempty"`
	ThreadID              string     `json:"thread_id,omitempty"`
	HeldTaskID            uuid.UUID  `json:"held_task_id"`
	HeldReason            string     `json:"held_reason"`
	EvidenceType          string     `json:"evidence_type"`
	EvidenceTaskID        *uuid.UUID `json:"evidence_task_id,omitempty"`
	ConfirmationReference string     `json:"confirmation_reference,omitempty"`
}

// BulkEmailTags adds and removes tags across many mailboxes in one call (the
// mailboxes list bulk bar). Mailbox ids the caller doesn't own and tag ids
// they haven't defined are ignored rather than erroring, so a stale
// selection can't fail the whole batch.
type BulkEmailTags struct {
	EmailIDs   []string `json:"email_ids" binding:"required,min=1,max=1000"`
	AddTags    []string `json:"add_tags" binding:"max=100"`
	RemoveTags []string `json:"remove_tags" binding:"max=100"`
}

// MailboxBulkRowStatus is the per-row outcome of a bulk SMTP/IMAP connect.
type MailboxBulkRowStatus string

const (
	// MailboxBulkConnected: the mailbox was validated and connected.
	MailboxBulkConnected MailboxBulkRowStatus = "connected"
	// MailboxBulkSkipped: the mailbox was already connected, so re-uploading
	// a file is safe.
	MailboxBulkSkipped MailboxBulkRowStatus = "skipped"
	// MailboxBulkFailed: the row was refused; Code says why.
	MailboxBulkFailed MailboxBulkRowStatus = "failed"
)

// MailboxBulkRow is one row's answer. Row echoes the caller's own row number
// so the dashboard can hand back the failed lines of the file it uploaded.
type MailboxBulkRow struct {
	Row     int                  `json:"row"`
	Email   string               `json:"email"`
	Status  MailboxBulkRowStatus `json:"status"`
	Code    string               `json:"code,omitempty"`
	Message string               `json:"message,omitempty"`
	ID      *uuid.UUID           `json:"id,omitempty"`
}

// MailboxBulkSummary counts the batch.
type MailboxBulkSummary struct {
	Total     int `json:"total"`
	Connected int `json:"connected"`
	Skipped   int `json:"skipped"`
	Failed    int `json:"failed"`
}

// MailboxBulkResult is the answer to POST /emails/onboarding/smtp-imap/bulk.
type MailboxBulkResult struct {
	Data    []MailboxBulkRow   `json:"data"`
	Summary MailboxBulkSummary `json:"summary"`
	// Allowance is the workspace's mailbox allowance after the batch, so the
	// dashboard can say how many more rows will fit without another call.
	Allowance *MailboxAllowance `json:"allowance,omitempty"`
}
