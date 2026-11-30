package portkeeper

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sort"
	"strings"
	"time"
	"unicode"
)

var (
	errGrantPort    = errors.New("port is not configured")
	errGrantInput   = errors.New("invalid IP, TTL, or comment")
	errGrantMissing = errors.New("temporary grant does not exist")
)

// ManualGrantInput targets one temporary port/IP pair. Zero TTL selects the
// current server default. Comment is optional and omitted on renewal to retain it.
type ManualGrantInput struct {
	IP         string  `json:"ip"`
	TTLSeconds int64   `json:"ttl_seconds,omitempty"`
	Comment    *string `json:"comment,omitempty"`
}

func parseGrantIP(raw string) (net.IP, error) {
	addr, err := netip.ParseAddr(raw)
	if err != nil || addr.Zone() != "" {
		return nil, errGrantInput
	}
	addr = addr.Unmap()
	if !addr.IsGlobalUnicast() && !addr.IsLoopback() && !addr.IsLinkLocalUnicast() {
		return nil, errGrantInput
	}
	return net.IP(addr.AsSlice()), nil
}

func (s *Server) configuredPortLocked(port uint16) bool {
	for _, rule := range s.rules {
		if rule.Port == port {
			return true
		}
	}
	return false
}

func (s *Server) grantLocked(port uint16, ip net.IP, ttl time.Duration, comment string, manual bool) (AccessState, error) {
	if !s.configuredPortLocked(port) {
		return AccessState{}, errGrantPort
	}
	if ip == nil {
		return AccessState{}, errGrantInput
	}

	now := time.Now()
	key := stateKey(port, ip.String())
	previous := s.entries[key]
	active := previous.ExpiresAt.After(now)
	entry := AccessState{Port: port, IP: ip.String(), ExpiresAt: now.Add(ttl).UTC(), Comment: comment, Manual: manual}
	if active {
		if previous.ExpiresAt.After(entry.ExpiresAt) {
			entry.ExpiresAt = previous.ExpiresAt
		}
		if !manual {
			entry.Comment = previous.Comment
			entry.Manual = previous.Manual
		}
	}
	if err := s.firewall.Refresh(port, ip, time.Until(entry.ExpiresAt)); err != nil {
		return AccessState{}, fmt.Errorf("update firewall allowlist: %w", err)
	}
	s.entries[key] = entry
	if err := s.saveLocked(); err != nil {
		var rollback error
		if active {
			s.entries[key] = previous
			rollback = s.firewall.Refresh(port, ip, time.Until(previous.ExpiresAt))
		} else {
			delete(s.entries, key)
			rollback = s.firewall.remove(port, ip)
		}
		return AccessState{}, errors.Join(fmt.Errorf("save access state: %w", err), rollback)
	}
	return entry, nil
}

const maxManualTTL = 365 * 24 * time.Hour

func (s *Server) manualGrantLocked(port uint16, input ManualGrantInput, renew bool) (AccessState, error) {
	ip, err := parseGrantIP(input.IP)
	if err != nil || input.TTLSeconds < 0 || input.TTLSeconds > int64(maxManualTTL/time.Second) {
		return AccessState{}, errGrantInput
	}
	ttl := s.ttl
	if ttl > maxManualTTL { ttl = maxManualTTL }
	if input.TTLSeconds > 0 {
		ttl = time.Duration(input.TTLSeconds) * time.Second
	}
	previous := s.entries[stateKey(port, ip.String())]
	active := previous.ExpiresAt.After(time.Now())
	if renew && !active {
		return AccessState{}, errGrantMissing
	}
	var comment string
	if active {
		comment = previous.Comment
	}
	if input.Comment != nil {
		comment = strings.TrimSpace(*input.Comment)
		if len(comment) > 256 || strings.ContainsFunc(*input.Comment, unicode.IsControl) {
			return AccessState{}, errGrantInput
		}
	}
	return s.grantLocked(port, ip, ttl, comment, true)
}

func (s *Server) revokeGrantLocked(port uint16, rawIP string) (AccessState, error) {
	ip, err := parseGrantIP(rawIP)
	if err != nil {
		return AccessState{}, err
	}
	key := stateKey(port, ip.String())
	previous := s.entries[key]
	if !previous.ExpiresAt.After(time.Now()) {
		return AccessState{}, errGrantMissing
	}
	if err := s.firewall.remove(port, ip); err != nil {
		return AccessState{}, fmt.Errorf("remove firewall grant: %w", err)
	}
	delete(s.entries, key)
	if err := s.saveLocked(); err != nil {
		s.entries[key] = previous
		return AccessState{}, errors.Join(
			fmt.Errorf("save access state: %w", err),
			s.firewall.Refresh(port, ip, time.Until(previous.ExpiresAt)),
		)
	}
	return previous, nil
}

func (s *Server) listGrantsLocked(port uint16) []AccessState {
	result := make([]AccessState, 0)
	for _, entry := range s.entries {
		if entry.Port == port && entry.ExpiresAt.After(time.Now()) {
			result = append(result, entry)
		}
	}
	sort.Slice(result, func(i, j int) bool { return result[i].IP < result[j].IP })
	return result
}

func (f Firewall) remove(port uint16, ip net.IP) error {
	return f.run("ipset", "del", setName(port, ip), ip.String(), "-exist")
}
