package models

import (
	"math"
	"strings"
	"time"

	"github.com/google/uuid"
)

// The Premium pool is the paid warmup tier above the Regular pool every paid
// plan includes. Internally it is the "top" pool type; "premium" stays the
// stored name of the Regular pool so existing rows and API values keep their meaning.
const WarmupPoolTop WarmupPoolType = "top"

// WarmupPoolTopID is the Premium pool migration 000424 seeds.
var WarmupPoolTopID = uuid.MustParse("77777777-aaaa-0000-0000-000000000003")

var BusinessPlanID = uuid.MustParse("00000000-0000-0000-0000-000000000130")

// PremiumPoolSize is one size a workspace may buy: how many of its mailboxes
// may hold a Premium pool slot, and what that costs a month in cents.
type PremiumPoolSize struct {
	Mailboxes    int   `json:"mailboxes"`
	MonthlyCents int64 `json:"monthly_cents"`
}

const (
	PremiumPoolFixedSize = 250
	// Reserve a positive size outside every historical offer for the integer column and Stripe metadata.
	PremiumPoolUnlimited            = math.MaxInt32
	premiumPoolBusinessMonthlyCents = 35000
	PremiumPoolLegacyBlock          = 10000
	PremiumPoolLegacyBlockCents     = 149000
	// A year costs ten months.
	PremiumPoolYearlyMonths = 10
)

// PremiumPoolSizes lists only the offers a workspace can buy today.
var PremiumPoolSizes = []PremiumPoolSize{
	{Mailboxes: PremiumPoolFixedSize, MonthlyCents: 14900},
	{Mailboxes: PremiumPoolUnlimited, MonthlyCents: 50000},
}

// PremiumPoolMonthlyCents accepts current offers and zero for removal.
func PremiumPoolMonthlyCents(size int) (int64, bool) {
	if size == 0 {
		return 0, true
	}
	for _, s := range PremiumPoolSizes {
		if s.Mailboxes == size {
			return s.MonthlyCents, true
		}
	}
	return 0, false
}

// Existing subscriptions and plan credits keep their original value, including retired sizes.
func existingPremiumPoolMonthlyCents(size int) (int64, bool) {
	if cents, ok := PremiumPoolMonthlyCents(size); ok {
		return cents, true
	}
	switch size {
	case 500:
		return 29000, true
	case 1000:
		return 49000, true
	case 2500:
		return 99000, true
	case 5000:
		return 169000, true
	case 10000:
		return 289000, true
	case 25000:
		return 599000, true
	}
	if size >= 50000 && size <= 1000000 && (size-50000)%PremiumPoolLegacyBlock == 0 {
		return 999000 + int64((size-50000)/PremiumPoolLegacyBlock)*PremiumPoolLegacyBlockCents, true
	}
	return 0, false
}

// Match the Business plan and its named variants from migration 000424.
func (p *Plan) IsBusiness() bool {
	if p == nil || p.IsAgencyPlan() {
		return false
	}
	if p.ID == BusinessPlanID {
		return true
	}
	if p.Name == nil {
		return false
	}
	name := strings.ToLower(strings.TrimSpace(*p.Name))
	return name == "business" || (p.PremiumPoolIncluded == PremiumPoolFixedSize && strings.HasPrefix(name, "business "))
}

func (p *Plan) premiumPoolNetCharge(size int, cents int64, yearly bool) int64 {
	if size <= p.PremiumPoolIncluded {
		return 0
	}
	if size == PremiumPoolUnlimited {
		// Business has a fixed Unlimited rate, independent of the value of its included slots.
		if p.IsBusiness() {
			cents = premiumPoolBusinessMonthlyCents
		}
	} else {
		base, _ := existingPremiumPoolMonthlyCents(p.PremiumPoolIncluded)
		cents = max(cents-base, 0)
	}
	if yearly {
		cents *= PremiumPoolYearlyMonths
	}
	return cents
}

// PremiumPoolCharge prices a new selection, including zero to remove the add-on.
func (p *Plan) PremiumPoolCharge(size int, yearly bool) (int64, bool) {
	price, ok := PremiumPoolMonthlyCents(size)
	return p.premiumPoolNetCharge(size, price, yearly), ok
}

// ExistingPremiumPoolCharge prices an item already on the subscription, including retired sizes.
func (p *Plan) ExistingPremiumPoolCharge(size int, yearly bool) (int64, bool) {
	price, ok := existingPremiumPoolMonthlyCents(size)
	return p.premiumPoolNetCharge(size, price, yearly), ok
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
	// Available requires Stripe, an enabled tier and a compatible client.
	Available bool `json:"available"`
	// Purchasable is false when the size cannot be changed here (agency-billed, no subscription, no product configured).
	Purchasable bool   `json:"purchasable"`
	Reason      string `json:"reason,omitempty"`
	Size        int    `json:"size"`
	Included    int    `json:"included"`
	// Effective is the slots the workspace holds: the larger of Size and Included.
	Effective int  `json:"effective"`
	Unlimited bool `json:"unlimited"`
	// Recurring price for this plan, including for sizes no longer on sale.
	CurrentChargeCents int64 `json:"current_charge_cents"`
	// Admitted is how many mailboxes hold a slot now; Qualifying how many meet the bar.
	Admitted   int  `json:"admitted"`
	Qualifying int  `json:"qualifying"`
	Yearly     bool `json:"yearly"`
	// ShareCap is zero for Unlimited.
	ShareCap int                    `json:"share_cap"`
	Sizes    []PremiumPoolSizeOffer `json:"sizes"`
	// Retained for older clients. No additional blocks are for sale.
	Block      int        `json:"block"`
	BlockCents int64      `json:"block_cents"`
	SweptAt    *time.Time `json:"swept_at,omitempty"`
}

// PremiumPoolSizeOffer is one size with what this workspace would pay for it.
type PremiumPoolSizeOffer struct {
	Mailboxes    int   `json:"mailboxes"`
	Unlimited    bool  `json:"unlimited"`
	MonthlyCents int64 `json:"monthly_cents"`
	YearlyCents  int64 `json:"yearly_cents"`
	// ChargeCents is what this workspace pays per interval after plan discounts.
	ChargeCents      int64 `json:"charge_cents"`
	BusinessDiscount bool  `json:"business_discount"`
	Included         bool  `json:"included"`
}

// ResolveWarmupTier names the pool the mailbox warms in from its stored pool type and slot.
func (e *Email) ResolveWarmupTier() {
	if e.WarmupPoolType == "" {
		return
	}
	e.WarmupTier = WarmupTierFor(WarmupPoolWithAdmission(e.WarmupPoolType, e.WarmupTopAdmittedAt))
}
