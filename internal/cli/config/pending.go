package config

import (
	"errors"
	"os"
	"path/filepath"
	"time"

	"gopkg.in/yaml.v3"
)

// PendingLogin is a sign-in waiting on its owner. It is what lets an agent that
// cannot hold a prompt open finish in a second command.
type PendingLogin struct {
	Host   string `yaml:"host"`
	APIURL string `yaml:"api_url"`
	Email  string `yaml:"email,omitempty"`
	// Session goes with the emailed code. Empty when only the browser can approve.
	Session     string `yaml:"session,omitempty"`
	DeviceCode  string `yaml:"device_code"`
	UserCode    string `yaml:"user_code"`
	ApprovalURL string `yaml:"approval_url"`
	AppURL      string `yaml:"app_url,omitempty"`
	// Replaces is the key id this sign-in supersedes, revoked once the new one works.
	Replaces  string    `yaml:"replaces,omitempty"`
	Interval  int       `yaml:"interval"`
	ExpiresAt time.Time `yaml:"expires_at"`
}

func pendingLoginPath() string { return filepath.Join(Dir(), "pending-login.yml") }

// LoadPendingLogin returns the waiting sign-in, or nil when there is none left to finish.
func LoadPendingLogin() (*PendingLogin, error) {
	raw, err := os.ReadFile(pendingLoginPath())
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	p := &PendingLogin{}
	if yaml.Unmarshal(raw, p) != nil || p.DeviceCode == "" || time.Now().After(p.ExpiresAt) {
		return nil, ClearPendingLogin()
	}
	return p, nil
}

func (p *PendingLogin) Save() error {
	raw, err := yaml.Marshal(p)
	if err != nil {
		return err
	}
	return writeFile(pendingLoginPath(), raw, 0o600)
}

// ClearPendingLogin forgets the waiting sign-in.
func ClearPendingLogin() error {
	if err := os.Remove(pendingLoginPath()); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return nil
}
