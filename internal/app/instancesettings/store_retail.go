package instancesettings

// StoreRetail is what a workspace pays for domains and mailboxes bought in the
// store: a flat monthly mailbox price, and the domain price GraphKit charges
// marked up by a percent plus a fixed amount.
type StoreRetail struct {
	// Pointers so a document from before this section keeps the compiled defaults.
	MailboxMonthlyMicros *int64 `json:"mailbox_monthly_micros"`
	// The same on the Agency and Agency Pro plans; unset, they follow the compiled ladder or a customised standard price.
	MailboxAgencyMicros     *int64 `json:"mailbox_agency_micros"`
	MailboxAgencyProMicros  *int64 `json:"mailbox_agency_pro_micros"`
	DomainMarkupPercent     *int   `json:"domain_markup_percent"`
	DomainMarkupFixedMicros *int64 `json:"domain_markup_fixed_micros"`
	// MailboxBillLeadDays is how many days before a workspace's billing day its mailbox months are collected.
	MailboxBillLeadDays *int `json:"mailbox_bill_lead_days"`
	// MinCardChargeMicros is the least a store charge puts on the card; the rest stays on the balance.
	MinCardChargeMicros *int64 `json:"min_card_charge_micros"`
	// Social seats a month, one price whatever the channel: every plan but the agency ones, Agency, and Agency Pro.
	SocialSeatMonthlyMicros   *int64 `json:"social_seat_monthly_micros"`
	SocialSeatAgencyMicros    *int64 `json:"social_seat_agency_micros"`
	SocialSeatAgencyProMicros *int64 `json:"social_seat_agency_pro_micros"`
	// SalesPaused refuses new domain and mailbox purchases; what is already bought keeps renewing and billing.
	SalesPaused bool `json:"sales_paused"`
}

const (
	StoreMailboxMonthlyDefault   int64 = 3_000_000
	StoreMailboxAgencyDefault    int64 = 2_800_000
	StoreMailboxAgencyProDefault int64 = 2_500_000
	StoreMailboxMonthlyMax       int64 = 100_000_000
	StoreDomainMarkupMax               = 500
	StoreDomainFixedMax          int64 = 100_000_000
	// Mailbox months are collected this many days ahead, so a failed payment has time before GraphKit's period starts.
	StoreBillLeadDefault = 5
	StoreBillLeadMin     = 2
	StoreBillLeadMax     = 10
	// Fewer, larger card charges: the card is charged at least this, topping the balance up.
	StoreMinCardDefault int64 = 10_000_000
	StoreMinCardFloor   int64 = 500_000
	StoreMinCardMax     int64 = 100_000_000
	// Social seat prices a month, by plan tier.
	SocialSeatMonthlyDefault   int64 = 49_000_000
	SocialSeatAgencyDefault    int64 = 32_000_000
	SocialSeatAgencyProDefault int64 = 19_000_000
	SocialSeatMax              int64 = 500_000_000
)

// DefaultStoreRetail sells mailboxes at $3 a month ($2.80 on Agency, $2.50 on Agency Pro) and domains at cost.
func DefaultStoreRetail() StoreRetail {
	monthly, pct, fixed, lead, minCard := StoreMailboxMonthlyDefault, 0, int64(0), StoreBillLeadDefault, StoreMinCardDefault
	seat, agency, agencyPro := SocialSeatMonthlyDefault, SocialSeatAgencyDefault, SocialSeatAgencyProDefault
	boxAgency, boxAgencyPro := StoreMailboxAgencyDefault, StoreMailboxAgencyProDefault
	return StoreRetail{MailboxMonthlyMicros: &monthly, MailboxAgencyMicros: &boxAgency, MailboxAgencyProMicros: &boxAgencyPro,
		DomainMarkupPercent: &pct, DomainMarkupFixedMicros: &fixed, MailboxBillLeadDays: &lead, MinCardChargeMicros: &minCard,
		SocialSeatMonthlyMicros: &seat, SocialSeatAgencyMicros: &agency, SocialSeatAgencyProMicros: &agencyPro}
}

// Normalize clamps every price into its accepted range and fills what is missing.
func (s *StoreRetail) Normalize() {
	monthly := StoreMailboxMonthlyDefault
	if s.MailboxMonthlyMicros != nil {
		monthly = max(0, min(*s.MailboxMonthlyMicros, StoreMailboxMonthlyMax))
	}
	pct := 0
	if s.DomainMarkupPercent != nil {
		pct = max(0, min(*s.DomainMarkupPercent, StoreDomainMarkupMax))
	}
	fixed := int64(0)
	if s.DomainMarkupFixedMicros != nil {
		fixed = max(0, min(*s.DomainMarkupFixedMicros, StoreDomainFixedMax))
	}
	boxAgency := mailboxTier(s.MailboxAgencyMicros, monthly, StoreMailboxAgencyDefault)
	boxAgencyPro := mailboxTier(s.MailboxAgencyProMicros, monthly, StoreMailboxAgencyProDefault)
	lead, minCard := s.MailboxBillLead(), s.MinCardCharge()
	s.MailboxMonthlyMicros, s.DomainMarkupPercent, s.DomainMarkupFixedMicros, s.MailboxBillLeadDays = &monthly, &pct, &fixed, &lead
	s.MinCardChargeMicros = &minCard
	s.MailboxAgencyMicros, s.MailboxAgencyProMicros = &boxAgency, &boxAgencyPro
	seat, agency, agencyPro := s.SocialSeatMonthly(), s.SocialSeatAgency(), s.SocialSeatAgencyPro()
	s.SocialSeatMonthlyMicros, s.SocialSeatAgencyMicros, s.SocialSeatAgencyProMicros = &seat, &agency, &agencyPro
}

func seatPrice(v *int64, def int64) int64 {
	if v == nil {
		return def
	}
	return max(0, min(*v, SocialSeatMax))
}

// SocialSeatMonthly is the resolved monthly social seat price on every plan but the agency ones.
func (s StoreRetail) SocialSeatMonthly() int64 {
	return seatPrice(s.SocialSeatMonthlyMicros, SocialSeatMonthlyDefault)
}

// SocialSeatAgency is the resolved monthly social seat price on the Agency plan.
func (s StoreRetail) SocialSeatAgency() int64 {
	return seatPrice(s.SocialSeatAgencyMicros, SocialSeatAgencyDefault)
}

// SocialSeatAgencyPro is the resolved monthly social seat price on the Agency Pro plan.
func (s StoreRetail) SocialSeatAgencyPro() int64 {
	return seatPrice(s.SocialSeatAgencyProMicros, SocialSeatAgencyProDefault)
}

// MinCardCharge is the resolved least card charge, never under what the card processor accepts.
func (s StoreRetail) MinCardCharge() int64 {
	if s.MinCardChargeMicros == nil {
		return StoreMinCardDefault
	}
	return max(StoreMinCardFloor, min(*s.MinCardChargeMicros, StoreMinCardMax))
}

// MailboxBillLead is the resolved lead in days, clamped to its range.
func (s StoreRetail) MailboxBillLead() int {
	if s.MailboxBillLeadDays == nil {
		return StoreBillLeadDefault
	}
	return max(StoreBillLeadMin, min(*s.MailboxBillLeadDays, StoreBillLeadMax))
}

// MailboxMonthly is the resolved monthly mailbox price.
func (s StoreRetail) MailboxMonthly() int64 {
	if s.MailboxMonthlyMicros == nil {
		return StoreMailboxMonthlyDefault
	}
	return *s.MailboxMonthlyMicros
}

// mailboxTier is an agency tier's mailbox price: what is set, else the compiled one while the standard price is the compiled one, else the standard price.
func mailboxTier(v *int64, standard, def int64) int64 {
	if v != nil {
		return max(0, min(*v, StoreMailboxMonthlyMax))
	}
	if standard == StoreMailboxMonthlyDefault {
		return def
	}
	return standard
}

// MailboxAgency is the resolved monthly mailbox price on the Agency plan.
func (s StoreRetail) MailboxAgency() int64 {
	return mailboxTier(s.MailboxAgencyMicros, s.MailboxMonthly(), StoreMailboxAgencyDefault)
}

// MailboxAgencyPro is the resolved monthly mailbox price on the Agency Pro plan.
func (s StoreRetail) MailboxAgencyPro() int64 {
	return mailboxTier(s.MailboxAgencyProMicros, s.MailboxMonthly(), StoreMailboxAgencyProDefault)
}

// MarkupPercent is the resolved domain markup percent.
func (s StoreRetail) MarkupPercent() int {
	if s.DomainMarkupPercent == nil {
		return 0
	}
	return *s.DomainMarkupPercent
}

// MarkupFixed is the resolved fixed domain markup.
func (s StoreRetail) MarkupFixed() int64 {
	if s.DomainMarkupFixedMicros == nil {
		return 0
	}
	return *s.DomainMarkupFixedMicros
}
