package models

import (
	"time"

	"github.com/google/uuid"
)

// The Premium pool is the paid warmup tier above the Regular pool every paid
// plan includes. Internally it is the "top" pool type; "premium" stays the
// stored name of the Regular pool so existing rows and API values keep their meaning.
const WarmupPoolTop WarmupPoolType = "top"

// WarmupPoolTopID is the Premium pool migration 000424 seeds.
var WarmupPoolTopID = uuid.MustParse("77777777-aaaa-0000-0000-000000000003")

// PremiumPoolSize is one size a workspace may buy: how many of its mailboxes
// may hold a Premium pool slot, and what that costs a month in cents.
type PremiumPoolSize struct {
	Mailboxes    int   `json:"mailboxes"`
	MonthlyCents int64 `json:"monthly_cents"`
}

// PremiumPoolSizes is the published ladder. Above the last size the workspace
// adds blocks of PremiumPoolBlock mailboxes at PremiumPoolBlockCents each.
var PremiumPoolSizes = []PremiumPoolSize{
	{Mailboxes: 250, MonthlyCents: 14900},
	{Mailboxes: 500, MonthlyCents: 29000},
	{Mailboxes: 1000, MonthlyCents: 49000},
	{Mailboxes: 2500, MonthlyCents: 99000},
	{Mailboxes: 5000, MonthlyCents: 169000},
	{Mailboxes: 10000, MonthlyCents: 289000},
	{Mailboxes: 25000, MonthlyCents: 599000},
	{Mailboxes: 50000, MonthlyCents: 999000},
}

const (
	PremiumPoolBlock      = 10000
	PremiumPoolBlockCents = 149000
	// PremiumPoolMaxMailboxes bounds a self-serve size; it is far above any fleet.
	PremiumPoolMaxMailboxes = 1000000
	// PremiumPoolYearlyMonths is what a year costs in months: two months free.
	PremiumPoolYearlyMonths = 10
)

// PremiumPoolMonthlyCents is the monthly price of a size, false when size is not one a workspace may buy.
func PremiumPoolMonthlyCents(size int) (int64, bool) {
	if size == 0 {
		return 0, true
	}
	for _, s := range PremiumPoolSizes {
		if s.Mailboxes == size {
			return s.MonthlyCents, true
		}
	}
	top := PremiumPoolSizes[len(PremiumPoolSizes)-1]
	if size <= top.Mailboxes || size > PremiumPoolMaxMailboxes || (size-top.Mailboxes)%PremiumPoolBlock != 0 {
		return 0, false
	}
	return top.MonthlyCents + int64((size-top.Mailboxes)/PremiumPoolBlock)*PremiumPoolBlockCents, true
}

// PremiumPoolCharge is what a workspace pays for size on top of the size its
// plan includes, for one billing interval; false when size is not for sale.
func PremiumPoolCharge(size, included int, yearly bool) (int64, bool) {
	price, ok := PremiumPoolMonthlyCents(size)
	if !ok {
		return 0, false
	}
	base, ok := PremiumPoolMonthlyCents(included)
	if !ok {
		base = 0
	}
	cents := max(price-base, 0)
	if yearly {
		cents *= PremiumPoolYearlyMonths
	}
	return cents, true
}

// The owner's say over a mailbox's Premium pool slot.
const (
	PremiumPoolPreferenceAuto   = "auto"
	PremiumPoolPreferencePrefer = "prefer"
	PremiumPoolPreferenceNever  = "never"
)

// ValidPremiumPoolPreference reports whether p is a preference the column accepts.
func ValidPremiumPoolPreference(p string) bool {
	switch p {
	case PremiumPoolPreferenceAuto, PremiumPoolPreferencePrefer, PremiumPoolPreferenceNever:
		return true
	}
	return false
}

// WarmupTier is the pool a mailbox warms in, in the names customers see.
type WarmupTier string

const (
	WarmupTierFree    WarmupTier = "free"
	WarmupTierRegular WarmupTier = "regular"
	WarmupTierPremium WarmupTier = "premium"
)

// WarmupTierFor names a pool type for customers.
func WarmupTierFor(poolType string) WarmupTier {
	switch poolType {
	case string(WarmupPoolTop):
		return WarmupTierPremium
	case string(WarmupPoolPremium):
		return WarmupTierRegular
	}
	return WarmupTierFree
}

// PremiumPoolStatus is a workspace's Premium pool: what it bought, what its
// plan includes, and how the slots are used.
type PremiumPoolStatus struct {
	// Available is false when the tier is off on this instance or billing is not Stripe.
	Available bool `json:"available"`
	// Purchasable is false when the size cannot be changed here (agency-billed, no subscription, no product configured).
	Purchasable bool   `json:"purchasable"`
	Reason      string `json:"reason,omitempty"`
	Size        int    `json:"size"`
	Included    int    `json:"included"`
	// Effective is the slots the workspace holds: the larger of Size and Included.
	Effective int `json:"effective"`
	// Admitted is how many mailboxes hold a slot now; Qualifying how many meet the bar.
	Admitted   int  `json:"admitted"`
	Qualifying int  `json:"qualifying"`
	Yearly     bool `json:"yearly"`
	// ShareCap is the most slots one workspace may hold while the tier is this size.
	ShareCap int                    `json:"share_cap"`
	Sizes    []PremiumPoolSizeOffer `json:"sizes"`
	// Block is the size step above the last listed size.
	Block      int        `json:"block"`
	BlockCents int64      `json:"block_cents"`
	SweptAt    *time.Time `json:"swept_at,omitempty"`
}

// PremiumPoolSizeOffer is one size with what this workspace would pay for it.
type PremiumPoolSizeOffer struct {
	Mailboxes    int   `json:"mailboxes"`
	MonthlyCents int64 `json:"monthly_cents"`
	YearlyCents  int64 `json:"yearly_cents"`
	// ChargeCents is what this workspace pays per interval after its plan's included size.
	ChargeCents int64 `json:"charge_cents"`
	Included    bool  `json:"included"`
}

// ResolveWarmupTier names the pool the mailbox warms in from its stored pool type and slot.
func (e *Email) ResolveWarmupTier() {
	if e.WarmupPoolType == "" {
		return
	}
	e.WarmupTier = WarmupTierFor(WarmupPoolWithAdmission(e.WarmupPoolType, e.WarmupTopAdmittedAt))
}
