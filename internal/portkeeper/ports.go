package portkeeper

import (
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"regexp"
)

var safeID = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)

func randomID(bytes int) (string, error) {
	buffer := make([]byte, bytes)
	if _, err := rand.Read(buffer); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(buffer), nil
}

// Older configurations have one rule per GUID. The initial ID is derived from
// the existing TCP port, shared by all its aliases, and persisted on config save.
func normalizePortIdentity(cfg *Config) error {
	byPort := make(map[uint16]string)
	byID := make(map[string]uint16)
	for _, rule := range cfg.Access {
		if rule.PortID == "" {
			continue
		}
		if !safeID.MatchString(rule.PortID) || (byPort[rule.Port] != "" && byPort[rule.Port] != rule.PortID) {
			return fmt.Errorf("invalid or conflicting stable port ID")
		}
		if previous, exists := byID[rule.PortID]; exists && previous != rule.Port {
			return fmt.Errorf("port ID must identify a single TCP port")
		}
		byPort[rule.Port] = rule.PortID
		byID[rule.PortID] = rule.Port
	}
	for i := range cfg.Access {
		rule := &cfg.Access[i]
		if rule.PortID == "" {
			rule.PortID = byPort[rule.Port]
		}
		if rule.PortID == "" {
			if cfg.Version == 2 {
				return fmt.Errorf("version 2 rules require a stable port ID")
			}
			rule.PortID = fmt.Sprintf("tcp-%d", rule.Port)
		}
		if previous, exists := byID[rule.PortID]; exists && previous != rule.Port {
			return fmt.Errorf("port ID must identify a single TCP port")
		}
		if rule.LegacyMode == "" {
			if rule.GUID == "" {
				rule.LegacyMode = "disabled"
			} else {
				rule.LegacyMode = "optional"
			}
		}
		switch rule.LegacyMode {
		case "disabled", "optional", "required":
		default:
			return fmt.Errorf("invalid legacy mode")
		}
		seen := make(map[string]bool)
		if len(rule.LegacyClients) > 512 {
			return fmt.Errorf("legacy client allowlist is too large")
		}
		for _, id := range rule.LegacyClients {
			if !safeID.MatchString(id) || seen[id] {
				return fmt.Errorf("invalid or duplicate legacy client ID")
			}
			seen[id] = true
		}
		byID[rule.PortID] = rule.Port
	}
	return nil
}
