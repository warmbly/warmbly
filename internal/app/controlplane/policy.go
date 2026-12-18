package controlplane

import "encoding/json"

// QualityRules is the effective deterministic gate. A campaign may pin a
// versioned quality policy; an unset field keeps the default.
type QualityRules struct {
	RequireOptOut     bool
	BlockMoney        bool
	WarnAITells       bool
	BlockUnsafeHTML   bool
	WarnRoleAddress   bool
	BlockPlaceholders bool
	MaxWords          int
	MaxSubjectWords   int
}

func DefaultQualityRules() QualityRules {
	return QualityRules{
		RequireOptOut: true, BlockMoney: true, WarnAITells: true,
		BlockUnsafeHTML: true, WarnRoleAddress: true, BlockPlaceholders: true,
		MaxWords: 200, MaxSubjectWords: 7,
	}
}

type qualityPolicyConfig struct {
	RequireOptOut     *bool `json:"require_opt_out"`
	BlockMoney        *bool `json:"block_money"`
	WarnAITells       *bool `json:"warn_ai_tells"`
	BlockUnsafeHTML   *bool `json:"block_unsafe_html"`
	WarnRoleAddress   *bool `json:"warn_role_address"`
	BlockPlaceholders *bool `json:"block_placeholders"`
	MaxWords          *int  `json:"max_words"`
	MaxSubjectWords   *int  `json:"max_subject_words"`
}

func ParseQualityRules(raw json.RawMessage) QualityRules {
	rules := DefaultQualityRules()
	if len(raw) == 0 {
		return rules
	}
	var cfg qualityPolicyConfig
	if json.Unmarshal(raw, &cfg) != nil {
		return rules
	}
	set := func(dst *bool, src *bool) {
		if src != nil {
			*dst = *src
		}
	}
	set(&rules.RequireOptOut, cfg.RequireOptOut)
	set(&rules.BlockMoney, cfg.BlockMoney)
	set(&rules.WarnAITells, cfg.WarnAITells)
	set(&rules.BlockUnsafeHTML, cfg.BlockUnsafeHTML)
	set(&rules.WarnRoleAddress, cfg.WarnRoleAddress)
	set(&rules.BlockPlaceholders, cfg.BlockPlaceholders)
	if cfg.MaxWords != nil {
		rules.MaxWords = *cfg.MaxWords
	}
	if cfg.MaxSubjectWords != nil {
		rules.MaxSubjectWords = *cfg.MaxSubjectWords
	}
	return rules
}

// RiskRules controls how an unverified or risky recipient is treated.
type RiskRules struct {
	AllowRiskyWithOverride bool
	BlockUnknown           bool
}

func DefaultRiskRules() RiskRules {
	return RiskRules{AllowRiskyWithOverride: true, BlockUnknown: false}
}

type riskPolicyConfig struct {
	AllowRiskyWithOverride *bool `json:"allow_risky_with_override"`
	BlockUnknown           *bool `json:"block_unknown"`
}

func ParseRiskRules(raw json.RawMessage) RiskRules {
	rules := DefaultRiskRules()
	if len(raw) == 0 {
		return rules
	}
	var cfg riskPolicyConfig
	if json.Unmarshal(raw, &cfg) != nil {
		return rules
	}
	if cfg.AllowRiskyWithOverride != nil {
		rules.AllowRiskyWithOverride = *cfg.AllowRiskyWithOverride
	}
	if cfg.BlockUnknown != nil {
		rules.BlockUnknown = *cfg.BlockUnknown
	}
	return rules
}
