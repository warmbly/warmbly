package models

import (
	"regexp"
	"strings"
	"time"

	"github.com/google/uuid"
)

type PartnerReferral struct {
	OrganizationID uuid.UUID
	ClickID        string
	OwnerEmail     string
	OwnerName      string
	CustomerID     string
	CreatedAt      time.Time
}

type PartnerErasure struct {
	ExternalID    uuid.UUID
	CustomerID    string
	ClickID       string
	NeedsCustomer bool
}

type PartnerPayment struct {
	OrganizationID uuid.UUID
	InvoiceID      string
	AmountCents    int64
	Interval       Duration
	PaidAt         time.Time
	CustomerID     string
	TransactionID  string
	Refunded       bool
	DeclineReason  PartnerDecline
	DeclinePending bool
}

// PartnerDecline is why a payment earns its affiliate no commission. The payment itself is unaffected.
type PartnerDecline string

const (
	PartnerDeclineEmail   PartnerDecline = "email"
	PartnerDeclineCard    PartnerDecline = "card"
	PartnerDeclineTaxID   PartnerDecline = "tax_id"
	PartnerDeclineAddress PartnerDecline = "address"
	PartnerDeclineDispute PartnerDecline = "dispute"
)

var partnerClickIDPattern = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)

func NormalizePartnerClickID(v string) string {
	v = strings.TrimSpace(v)
	if !partnerClickIDPattern.MatchString(v) || v == "clk_" {
		return ""
	}
	return v
}
