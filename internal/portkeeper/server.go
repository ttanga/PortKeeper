package portkeeper

import (
	"errors"
	"fmt"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
)

type Server struct {
	bootID              string
	digestNonces        map[string]digestNonce
	adminNonces         map[string]time.Time
	nextLegacyMissAudit time.Time

	trustedProxies []string
	guidPorts      map[string]uint16
	rules          []AccessRule
	interfaces     []string
	ttl            time.Duration
	firewall       Firewall
	store          StateStore
	limiter        *RateLimiter
	mu             sync.Mutex
	entries        map[string]AccessState
}

type AccessResponse struct {
	Status    string `json:"status"`
	IP        string `json:"ip"`
	Port      uint16 `json:"port"`
	ExpiresIn int64  `json:"expires_in"`
}

func NewServer(cfg Config, ttl time.Duration, fw Firewall, store StateStore, entries []AccessState) *Server {
	cfg.Access = append([]AccessRule(nil), cfg.Access...)
	_ = normalizePortIdentity(&cfg)
	guidPorts := make(map[string]uint16, len(cfg.Access))
	for _, rule := range cfg.Access {
		if rule.LegacyGUIDEnabled() {
			guidPorts[rule.GUID] = rule.Port
		}
	}
	rateLimitWindow, err := time.ParseDuration(cfg.RateLimitWindow)
	if err != nil || rateLimitWindow <= 0 {
		rateLimitWindow = time.Minute
	}
	rateLimitRequests := cfg.RateLimitRequests
	if rateLimitRequests <= 0 {
		rateLimitRequests = 10
	}
	state := make(map[string]AccessState, len(entries))
	for _, entry := range entries {
		state[stateKey(entry.Port, entry.IP)] = entry
	}
	bootID, _ := randomID(24)
	return &Server{
		bootID:         bootID,
		digestNonces:   make(map[string]digestNonce),
		adminNonces:    make(map[string]time.Time),
		guidPorts:      guidPorts,
		trustedProxies: append([]string(nil), cfg.TrustedProxies...),
		rules:          append([]AccessRule(nil), cfg.Access...),
		interfaces:     append([]string(nil), cfg.Firewall.ProtectedInterfaces...),
		ttl:            ttl,
		firewall:       fw,
		store:          store,
		limiter:        NewRateLimiter(rateLimitRequests, rateLimitWindow),
		entries:        state,
	}
}

func (s *Server) ApplyConfig(cfg Config, ttl time.Duration) error {
	rateWindow, err := time.ParseDuration(cfg.RateLimitWindow)
	if err != nil || rateWindow <= 0 {
		rateWindow = time.Minute
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	oldRules := append([]AccessRule(nil), s.rules...)
	oldPortsSet := make(map[uint16]struct{}, len(s.rules))
	for _, rule := range s.rules {
		oldPortsSet[rule.Port] = struct{}{}
	}
	cfg.Access = append([]AccessRule(nil), cfg.Access...)
	if err := normalizePortIdentity(&cfg); err != nil {
		return err
	}
	newPortsSet := make(map[uint16]struct{}, len(cfg.Access))
	newGUIDPorts := make(map[string]uint16, len(cfg.Access))
	for _, rule := range cfg.Access {
		if rule.LegacyGUIDEnabled() {
			newGUIDPorts[rule.GUID] = rule.Port
		}
		newPortsSet[rule.Port] = struct{}{}
	}
	unionPorts := make(map[uint16]struct{}, len(oldPortsSet)+len(newPortsSet))
	oldPorts := make([]uint16, 0, len(oldPortsSet))
	newPorts := make([]uint16, 0, len(newPortsSet))
	for port := range oldPortsSet {
		oldPorts = append(oldPorts, port)
		unionPorts[port] = struct{}{}
	}
	for port := range newPortsSet {
		newPorts = append(newPorts, port)
		unionPorts[port] = struct{}{}
	}
	union := make([]uint16, 0, len(unionPorts))
	for port := range unionPorts {
		union = append(union, port)
	}

	oldEntries := make([]AccessState, 0, len(s.entries))
	for _, entry := range s.entries {
		if entry.ExpiresAt.After(time.Now()) {
			oldEntries = append(oldEntries, entry)
		}
	}
	restoreOldFirewall := func() {
		_ = s.firewall.EnsureRulesWithPausedOnInterfaces(oldRules, nil, s.interfaces)
		for _, port := range union {
			_ = s.firewall.FlushPort(port)
		}
		for _, entry := range oldEntries {
			ip := net.ParseIP(entry.IP)
			if ip != nil && entry.ExpiresAt.After(time.Now()) {
				_ = s.firewall.Refresh(entry.Port, ip, time.Until(entry.ExpiresAt))
			}
		}
		_ = s.store.Save(oldEntries)
	}

	if err := s.firewall.EnsureRulesWithPausedOnInterfaces(cfg.Access, nil, cfg.Firewall.ProtectedInterfaces); err != nil {
		restoreOldFirewall()
		return fmt.Errorf("rebuild firewall chains: %w", err)
	}
	for _, port := range union {
		if err := s.firewall.FlushPort(port); err != nil {
			restoreOldFirewall()
			return fmt.Errorf("clear old firewall set for port %d: %w", port, err)
		}
	}

	nextEntries := make(map[string]AccessState)
	persisted := make([]AccessState, 0, len(oldEntries))
	for _, entry := range oldEntries {
		if _, keep := newPortsSet[entry.Port]; !keep {
			continue
		}
		ip := net.ParseIP(entry.IP)
		if ip == nil {
			continue
		}
		if err := s.firewall.Refresh(entry.Port, ip, time.Until(entry.ExpiresAt)); err != nil {
			restoreOldFirewall()
			return fmt.Errorf("restore active access for port %d: %w", entry.Port, err)
		}
		nextEntries[stateKey(entry.Port, entry.IP)] = entry
		persisted = append(persisted, entry)
	}
	if err := s.store.Save(persisted); err != nil {
		restoreOldFirewall()
		return fmt.Errorf("save filtered access state: %w", err)
	}

	s.guidPorts = newGUIDPorts
	s.trustedProxies = append([]string(nil), cfg.TrustedProxies...)
	s.rules = append([]AccessRule(nil), cfg.Access...)
	s.interfaces = append([]string(nil), cfg.Firewall.ProtectedInterfaces...)
	s.ttl = ttl
	s.limiter = NewRateLimiter(cfg.RateLimitRequests, rateWindow)
	s.entries = nextEntries
	return nil
}

// GrantAccess adds the requesting IP to the allowlist for a configured port.
func (s *Server) GrantAccess(port uint16, ip net.IP) (time.Time, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	entry, err := s.grantLocked(port, ip, s.ttl, "", false)
	return entry.ExpiresAt, err
}

// CurrentIPAccess returns active temporary grants for the given peer IP.
func (s *Server) CurrentIPAccess(ip net.IP) []AccessState {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := time.Now()
	result := make([]AccessState, 0)
	for _, entry := range s.entries {
		if entry.IP == ip.String() && entry.ExpiresAt.After(now) {
			result = append(result, entry)
		}
	}
	return result
}

func stateKey(port uint16, ip string) string {
	return fmt.Sprintf("%d|%s", port, ip)
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	if strings.HasPrefix(r.URL.Path, automationGrantPrefix) {
		s.digestGrant(w, r)
		return
	}
	s.legacyGrant(w, r)
}

func (s *Server) clientIP(r *http.Request) (net.IP, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return requestIP(r, s.trustedProxies)
}

func requestIP(r *http.Request, trustedProxies []string) (net.IP, error) {
	peer, err := remoteIP(r.RemoteAddr)
	if err != nil {
		return nil, err
	}
	if trustedProxy(peer, trustedProxies) {
		values := r.Header.Values("X-Real-IP")
		if len(values) == 1 {
			if ip, err := parseGrantIP(values[0]); err == nil {
				return ip, nil
			}
		}
		return nil, errors.New("trusted proxy must provide one valid X-Real-IP")
	}
	return peer, nil
}

func remoteIP(remoteAddr string) (net.IP, error) {
	host, _, err := net.SplitHostPort(remoteAddr)
	if err != nil {
		return nil, err
	}
	ip := net.ParseIP(host)
	if ip == nil {
		return nil, errors.New("remote address is not an IP")
	}
	return ip, nil
}

func (s *Server) saveLocked() error {
	entries := make([]AccessState, 0, len(s.entries))
	for key, entry := range s.entries {
		if entry.ExpiresAt.After(time.Now()) {
			entries = append(entries, entry)
		} else {
			delete(s.entries, key)
		}
	}
	return s.store.Save(entries)
}
