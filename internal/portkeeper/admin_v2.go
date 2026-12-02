package portkeeper

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"encoding/hex"
	"path/filepath"
	"errors"
	"fmt"
	"net/http"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"

	"gopkg.in/yaml.v3"
)

func (c *adminController) v2Browser(actor string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.TLS == nil || (r.Method != http.MethodGet && !validBrowserMutation(r)) {
			v2Error(w, http.StatusForbidden, "secure_browser_request_required")
			return
		}
		c.v2Admin(w, r, actor)
	}
}

func (c *adminController) v2Admin(w http.ResponseWriter, r *http.Request, actor string) {
	prefix := adminPrefix
	if strings.HasPrefix(r.URL.Path, "/api/v2/browser/") {
		prefix = "/api/v2/browser/"
	}
	path := adminSegments(r, prefix)
	if len(path) == 0 {
		v2Error(w, http.StatusNotFound, "unknown_endpoint")
		return
	}
	if path[0] != "audit" && (r.URL.RawQuery != "" || r.URL.ForceQuery) {
		v2Error(w, http.StatusBadRequest, "invalid_query")
		return
	}
	switch {
	case len(path) == 1 && path[0] == "password":
		if c.changePassword == nil {
			v2Error(w, http.StatusServiceUnavailable, "browser_admin_unavailable")
			return
		}
		c.changePassword(w, r)
	case path[0] == "clients":
		c.mu.Lock()
		defer c.mu.Unlock()
		c.service.automationAdminHTTP(w, r, path)
	case len(path) == 3 && path[0] == "ports" && path[2] == "clients":
		c.mu.Lock()
		defer c.mu.Unlock()
		c.service.portClientsHTTP(w, r, path[1])
	case len(path) <= 3 && path[0] == "ports":
		c.portsHTTP(w, r, path)
	case len(path) == 2 && path[0] == "tls" && path[1] == "validate":
		c.validateTLSHTTP(w, r)
	case len(path) == 2 && path[0] == "tls" && path[1] == "prepare":
		c.prepareTLSHTTP(w, r)
	case len(path) == 2 && path[0] == "tls" && path[1] == "apply":
		c.applyTLSHTTP(w, r)
	case len(path) == 2 && path[0] == "tls" && path[1] == "confirm":
		c.confirmTLSHTTP(w, r)
	case len(path) == 2 && path[0] == "tls" && path[1] == "status":
		c.tlsStatusHTTP(w, r)
	case len(path) == 1 && path[0] == "settings":
		c.settingsHTTP(w, r)
	case len(path) == 1 && path[0] == "transfer":
		c.transferHTTP(w, r)
	case len(path) == 1 && path[0] == "firewall" && r.Method == http.MethodPost:
		c.applyV2Firewall(w)
	case len(path) == 1 && path[0] == "info" && r.Method == http.MethodGet:
		c.infoV2(w)
	case len(path) <= 2 && path[0] == "devices":
		c.devicesHTTP(w, r, path)
	case len(path) >= 2 && len(path) <= 3 && path[0] == "grants":
		port, err := strconv.ParseUint(path[1], 10, 16)
		if err != nil || port == 0 {
			v2Error(w, http.StatusNotFound, "port_not_found")
			return
		}
		action := ""
		if len(path) == 3 {
			action = path[2]
		}
		c.service.manualGrantHTTP(w, r, actor, uint16(port), action)
	case len(path) == 1 && path[0] == "access":
		c.currentAccessV2(w, r, actor)
	case len(path) == 2 && path[0] == "update":
		c.updateHTTP(w, r, path[1])
	case len(path) == 1 && path[0] == "audit" && r.Method == http.MethodGet:
		c.service.auditHTTP(w, r)
	default:
		v2Error(w, http.StatusNotFound, "unknown_endpoint")
	}
}

// BuildVersion is injected by the packager.
var BuildVersion = "development"

func (c *adminController) infoV2(w http.ResponseWriter) {
	c.service.mu.Lock()
	defer c.service.mu.Unlock()
	registry, _ := readDevices(c.service.store.Path)
	capabilities := []string{"ports", "automation", "legacy", "manual_grants", "devices", "audit", "settings", "firewall", "admin_password"}
	if c.service.store.Path == managedStatePath && updaterAvailable(updateRoot) {
		capabilities = append(capabilities, "updater")
	}
	result := map[string]any{
		"server_id": registry.ServerID, "version": BuildVersion, "server_time": time.Now().UTC(),
		"capabilities": capabilities,
	}
	if c.service.store.Path == managedStatePath {
		if status, err := readUpdateStatus(updateRoot); err == nil { result["update"] = status }
	}
	writeAdminJSON(w, http.StatusOK, result)
}

func (c *adminController) devicesHTTP(w http.ResponseWriter, r *http.Request, path []string) {
	state := c.service.store.Path
	if len(path) == 1 && r.Method == http.MethodGet {
		devices, err := ListAdminDevices(state)
		if err != nil {
			v2Error(w, http.StatusInternalServerError, "registry_unavailable")
			return
		}
		writeAdminJSON(w, http.StatusOK, map[string]any{"devices": devices})
		return
	}
	if len(path) == 2 && r.Method == http.MethodPut {
		var input struct { Name string `json:"name"` }
		if decodeV2(w, r, &input) != nil {
			v2Error(w, http.StatusBadRequest, "invalid_device_name")
			return
		}
		c.service.mu.Lock()
		defer c.service.mu.Unlock()
		err := RenameAdminDevice(state, path[1], input.Name)
		switch {
		case errors.Is(err, errInvalidDeviceName):
			v2Error(w, http.StatusBadRequest, "invalid_device_name")
		case errors.Is(err, errDeviceMissing):
			v2Error(w, http.StatusNotFound, "device_not_found")
		case err != nil:
			v2Error(w, http.StatusInternalServerError, "registry_write_failed")
		default:
			writeAdminJSON(w, http.StatusOK, map[string]bool{"renamed": true})
		}
		return
	}
	if len(path) == 2 && r.Method == http.MethodDelete {
		c.service.mu.Lock()
		defer c.service.mu.Unlock()
		if err := RevokeAdminDevice(state, path[1]); errors.Is(err, errDeviceMissing) {
			v2Error(w, http.StatusNotFound, "device_not_found")
		} else if err != nil {
			v2Error(w, http.StatusInternalServerError, "registry_write_failed")
		} else {
			writeAdminJSON(w, http.StatusOK, map[string]bool{"revoked": true})
		}
		return
	}
	v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
}

func (c *adminController) currentAccessV2(w http.ResponseWriter, r *http.Request, actor string) {
	var input struct {
		Port uint16 `json:"port"`
	}
	switch r.Method {
	case http.MethodPost:
		if decodeV2(w, r, &input) != nil || input.Port == 0 {
			v2Error(w, http.StatusBadRequest, "invalid_port")
			return
		}
	case http.MethodGet:
	default:
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	s := c.service
	if r.Method == http.MethodGet {
		ip, err := s.clientIP(r)
		if err != nil {
			v2Error(w, http.StatusBadRequest, "invalid_source")
			return
		}
		writeAdminJSON(w, http.StatusOK, map[string]any{"ip": ip.String(), "entries": s.CurrentIPAccess(ip), "server_time": time.Now().UTC()})
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	ip, err := requestIP(r, s.trustedProxies)
	if err != nil {
		v2Error(w, http.StatusBadRequest, "invalid_source")
		return
	}
	event := AuditEvent{Method: "admin_current_ip", Actor: actor, Verified: true, Port: input.Port,
		SourceIP: ip.String(), TargetIP: ip.String(), Result: "denied"}
	s.manualAuditIdentity(&event, r)
	defer func() { s.auditLocked(event) }()
	entry, err := s.grantLocked(input.Port, ip, s.ttl, "", false)
	if errors.Is(err, errGrantPort) {
		event.Reason = "port_not_found"
		v2Error(w, http.StatusNotFound, event.Reason)
		return
	}
	if err != nil {
		event.Reason = "grant_operation_failed"
		v2Error(w, http.StatusInternalServerError, event.Reason)
		return
	}
	event.Result = "ok"
	event.ExpiresAt = &entry.ExpiresAt
	writeAdminJSON(w, http.StatusOK, entry)
}

func (s *Server) auditHTTP(w http.ResponseWriter, r *http.Request) {
	params, err := r.URL.Query(), error(nil)
	if r.URL.RawQuery != "" {
		params, err = parseBoundedQuery(r, "limit", "before", "port", "actor", "method", "result")
	}
	if err != nil {
		v2Error(w, http.StatusBadRequest, "invalid_query")
		return
	}
	limit := 50
	if params.Has("limit") {
		limit, err = strconv.Atoi(params.Get("limit"))
	}
	var before time.Time
	if err == nil && params.Has("before") {
		before, err = time.Parse(time.RFC3339Nano, params.Get("before"))
	}
	port := uint64(0)
	if err == nil && params.Has("port") {
		port, err = strconv.ParseUint(params.Get("port"), 10, 16)
	}
	if err != nil || limit < 1 || limit > 100 {
		v2Error(w, http.StatusBadRequest, "invalid_query")
		return
	}
	s.mu.Lock()
	events, err := s.readAuditLocked()
	registry, registryErr := s.readAutomationLocked()
	s.mu.Unlock()
	if registryErr == nil {
		for i := range events {
			if events[i].Method == "digest" && events[i].Verified && events[i].ActorName == "" {
				events[i].ActorName = registry.Clients[events[i].Actor].Name
			}
		}
	}
	if err != nil {
		v2Error(w, http.StatusInternalServerError, "audit_unavailable")
		return
	}
	page := make([]AuditEvent, 0, limit)
	var next string
	for i := len(events) - 1; i >= 0; i-- {
		event := events[i]
		if (!before.IsZero() && !event.Time.Before(before)) || (port > 0 && event.Port != uint16(port)) ||
			(params.Has("actor") && params.Get("actor") != event.Actor) ||
			(params.Has("method") && params.Get("method") != event.Method) ||
			(params.Has("result") && params.Get("result") != event.Result) {
			continue
		}
		if len(page) == limit {
			next = page[len(page)-1].Time.Format(time.RFC3339Nano)
			break
		}
		page = append(page, event)
	}
	writeAdminJSON(w, http.StatusOK, map[string]any{"events": page, "next_before": next})
}

type portChange struct {
	Revision       string       `json:"revision"`
	Rules          []AccessRule `json:"rules"`
	ClientRevision uint64       `json:"client_revision,omitempty"`
	InitialClients []string     `json:"initial_clients,omitempty"`
}

func configRevision(cfg Config) string {
	data, _ := yaml.Marshal(cfg)
	return sha256Hex(string(data))
}

func (c *adminController) portsHTTP(w http.ResponseWriter, r *http.Request, path []string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	cfg, _, err := LoadConfig(c.configPath)
	if err != nil {
		v2Error(w, http.StatusInternalServerError, "config_unavailable")
		return
	}
	revision := configRevision(cfg)
	if len(path) == 1 && r.Method == http.MethodGet {
		rules := append([]AccessRule{}, cfg.Access...)
		writeAdminJSON(w, http.StatusOK, map[string]any{"revision": revision, "rules": rules, "public_base_url": cfg.PublicBaseURL})
		return
	}
	var change portChange
	if decodeV2(w, r, &change) != nil {
		v2Error(w, http.StatusBadRequest, "invalid_port_change")
		return
	}
	if change.Revision != revision {
		v2Error(w, http.StatusConflict, "revision_conflict")
		return
	}
	creating := len(path) == 1 && r.Method == http.MethodPost
	if !creating && (change.InitialClients != nil || change.ClientRevision != 0) {
		v2Error(w, http.StatusBadRequest, "initial_clients_only_on_creation")
		return
	}
	var newPortID string
	next := cfg
	next.Version = 2
	next.Access = append([]AccessRule{}, cfg.Access...)
	switch {
	case len(path) == 1 && r.Method == http.MethodPost && len(change.Rules) == 1:
		rule := change.Rules[0]
		if slices.ContainsFunc(cfg.Access, func(existing AccessRule) bool { return existing.Port == rule.Port }) ||
			rule.GUID != "" {
			v2Error(w, http.StatusBadRequest, "invalid_port_change")
			return
		}
		rule.PortID, err = randomID(18)
		newPortID = rule.PortID
		next.Access = append(next.Access, rule)
	case len(path) == 2 && (r.Method == http.MethodPut || r.Method == http.MethodDelete):
		id := path[1]
		original := make([]AccessRule, 0)
		for _, rule := range cfg.Access {
			if rule.PortID == id {
				original = append(original, rule)
			}
		}
		if len(original) == 0 {
			v2Error(w, http.StatusNotFound, "port_not_found")
			return
		}
		next.Access = slices.DeleteFunc(next.Access, func(rule AccessRule) bool { return rule.PortID == id })
		if r.Method == http.MethodPut {
			if len(change.Rules) != len(original) {
				v2Error(w, http.StatusBadRequest, "alias_count_changed")
				return
			}
			for i, rule := range change.Rules {
				if rule.Port != original[i].Port || rule.GUID != original[i].GUID {
					v2Error(w, http.StatusBadRequest, "port_or_alias_changed")
					return
				}
				rule.PortID = id
				if rule.GUID == "" && rule.LegacyEnabled != nil && *rule.LegacyEnabled {
					rule.GUID, err = randomID(24)
					if err != nil {
						v2Error(w, http.StatusInternalServerError, "random_unavailable")
						return
					}
				}
				next.Access = append(next.Access, rule)
			}
		}
	case len(path) == 3 && path[2] == "rotate" && r.Method == http.MethodPost && len(change.Rules) == 1:
		guid := change.Rules[0].GUID
		i := slices.IndexFunc(next.Access, func(rule AccessRule) bool { return rule.PortID == path[1] && rule.GUID == guid })
		if i < 0 || guid == "" {
			v2Error(w, http.StatusNotFound, "legacy_alias_not_found")
			return
		}
		next.Access[i].GUID, err = randomID(24)
	default:
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	if err != nil {
		v2Error(w, http.StatusInternalServerError, "random_unavailable")
		return
	}
	next, ttl, err := ValidateConfig(next)
	if err != nil {
		v2Error(w, http.StatusBadRequest, "invalid_port_change")
		return
	}
	staged := false
	if len(change.InitialClients) > 0 {
		status, reason := c.service.stagePortClients(newPortID, change.ClientRevision, change.InitialClients)
		if status != http.StatusOK {
			v2Error(w, status, reason)
			return
		}
		staged = true
	}
	if err := c.persistConfig(next, ttl, true); err != nil {
		if staged {
			c.service.unstagePortClients(newPortID)
		}
		v2Error(w, http.StatusInternalServerError, "config_apply_failed")
		return
	}
	writeAdminJSON(w, http.StatusOK, map[string]any{"revision": configRevision(next), "rules": next.Access, "public_base_url": next.PublicBaseURL})
}

func (c *adminController) settingsHTTP(w http.ResponseWriter, r *http.Request) {
	c.mu.Lock()
	defer c.mu.Unlock()
	cfg, _, err := LoadConfig(c.configPath)
	if err != nil {
		v2Error(w, http.StatusInternalServerError, "config_unavailable")
		return
	}
	revision := configRevision(cfg)
	rules := cfg.Access
	cfg.Access = nil
	switch r.Method {
	case http.MethodGet:
		writeAdminJSON(w, http.StatusOK, map[string]any{"revision": revision, "config": cfg})
	case http.MethodPatch:
		next := cfg
		var change struct {
			Revision string `json:"revision"`
			Config struct {
				PublicBaseURL *string `json:"public_base_url"`
				DefaultTTL *string `json:"default_ttl"`
				RateLimitRequests *int `json:"rate_limit_requests"`
				RateLimitWindow *string `json:"rate_limit_window"`
				TrustedProxies *[]string `json:"trusted_proxies"`
				Firewall *struct {
					ProtectedInterfaces *[]string `json:"protected_interfaces"`
				} `json:"firewall"`
			} `json:"config"`
		}
		if decodeV2(w, r, &change) != nil {
			v2Error(w, http.StatusBadRequest, "invalid_settings_payload")
			return
		}
		if change.Revision != revision {
			v2Error(w, http.StatusConflict, "revision_conflict")
			return
		}
		p := change.Config
		if p.PublicBaseURL != nil {
			next.PublicBaseURL = *p.PublicBaseURL
		}
		if p.DefaultTTL != nil {
			next.DefaultTTL = *p.DefaultTTL
		}
		if p.RateLimitRequests != nil {
			next.RateLimitRequests = *p.RateLimitRequests
		}
		if p.RateLimitWindow != nil {
			next.RateLimitWindow = *p.RateLimitWindow
		}
		if p.TrustedProxies != nil {
			next.TrustedProxies = *p.TrustedProxies
		}
		if p.Firewall != nil && p.Firewall.ProtectedInterfaces != nil {
			next.Firewall.ProtectedInterfaces = *p.Firewall.ProtectedInterfaces
		}
		next.Version, next.Access = cfg.Version, rules
		next.ListenAddr, next.StateFile = cfg.ListenAddr, cfg.StateFile
		next.Admin.Enabled, next.Admin.ListenAddr = cfg.Admin.Enabled, cfg.Admin.ListenAddr
		// TLS key paths are host-level settings for the v2 API.
		next.Admin = cfg.Admin
		next, ttl, err := ValidateConfig(next)
		if err != nil {
			code := "invalid_settings"
			switch {
			case strings.HasPrefix(err.Error(), "protected interface "):
				code = "protected_interface_not_found"
			case strings.HasPrefix(err.Error(), "invalid protected interface "):
				code = "invalid_protected_interface"
			case strings.HasPrefix(err.Error(), "duplicate protected interface "):
				code = "duplicate_protected_interface"
			case strings.HasPrefix(err.Error(), "trusted_proxies"):
				code = "invalid_trusted_proxies"
			case strings.HasPrefix(err.Error(), "public_base_url"):
				code = "invalid_public_base_url"
			case strings.HasPrefix(err.Error(), "default_ttl"):
				code = "invalid_default_ttl"
			case strings.HasPrefix(err.Error(), "rate_limit_requests"):
				code = "invalid_rate_limit_requests"
			case strings.HasPrefix(err.Error(), "rate_limit_window"):
				code = "invalid_rate_limit_window"
			}
			v2Error(w, http.StatusBadRequest, code)
			return
		}
		if err := c.persistConfig(next, ttl, true); err != nil {
			v2Error(w, http.StatusInternalServerError, "config_apply_failed")
			return
		}
		revision := configRevision(next)
		next.Access = nil
		writeAdminJSON(w, http.StatusOK, map[string]any{"revision": revision, "config": next})
	default:
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
	}
}

func (c *adminController) applyV2Firewall(w http.ResponseWriter) {
	c.mu.Lock()
	defer c.mu.Unlock()
	cfg, ttl, err := LoadConfig(c.configPath)
	if err != nil || c.service.ApplyConfig(cfg, ttl) != nil {
		v2Error(w, http.StatusInternalServerError, "firewall_apply_failed")
		return
	}
	writeAdminJSON(w, http.StatusOK, map[string]bool{"applied": true})
}

func (c *adminController) persistConfig(cfg Config, ttl time.Duration, atomic bool) error {
	if cfg.Admin.Enabled && cfg.Admin.HTTPS {
		if _, err := tls.LoadX509KeyPair(cfg.Admin.TLSCertFile, cfg.Admin.TLSKeyFile); err != nil {
			return fmt.Errorf("unreadable TLS certificate or key")
		}
	}
	oldData, err := os.ReadFile(c.configPath)
	if err != nil {
		return err
	}
	if err := c.backupConfig(oldData); err != nil {
		return err
	}
	encoded, err := yaml.Marshal(cfg)
	if err != nil {
		return err
	}
	write := func(data []byte) error {
		if atomic {
			return atomicWrite(c.configPath, data, 0640)
		}
		return os.WriteFile(c.configPath, data, 0640)
	}
	if err := write(encoded); err != nil {
		return err
	}
	if err := c.service.ApplyConfig(cfg, ttl); err != nil {
		return errors.Join(err, write(oldData))
	}
	return nil
}

 // validateTLSHTTP previews a certificate rotation without modifying the running
 // configuration. The client must persist the returned public certificate
 // before a subsequent activation request.
func (c *adminController) validateTLSHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	var input struct {
		CertFile string `json:"tls_cert_file"`
		KeyFile string `json:"tls_key_file"`
	}
	if decodeV2(w, r, &input) != nil {
		v2Error(w, http.StatusBadRequest, "invalid_tls_payload")
		return
	}
	for _, path := range []string{input.CertFile, input.KeyFile} {
		if !filepath.IsAbs(path) {
			v2Error(w, http.StatusBadRequest, "invalid_tls_path")
			return
		}
		info, err := os.Stat(path)
		if err != nil || !info.Mode().IsRegular() || info.Size() > 1048576 {
			v2Error(w, http.StatusBadRequest, "tls_file_unavailable")
			return
		}
	}
	pair, err := tls.LoadX509KeyPair(input.CertFile, input.KeyFile)
	if err != nil || len(pair.Certificate) == 0 {
		v2Error(w, http.StatusBadRequest, "invalid_tls_certificate_or_key")
		return
	}
	leaf, err := x509.ParseCertificate(pair.Certificate[0])
	if err != nil {
		v2Error(w, http.StatusBadRequest, "invalid_tls_certificate_or_key")
		return
	}
	now := time.Now()
	if now.Before(leaf.NotBefore) || !now.Before(leaf.NotAfter) {
		v2Error(w, http.StatusBadRequest, "tls_certificate_outside_validity")
		return
	}
	writeAdminJSON(w, http.StatusOK, map[string]any{
		"certificate": string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leaf.Raw})),
		"not_before": leaf.NotBefore,
		"not_after": leaf.NotAfter,
		"restart_required": true,
		"fingerprint": fmt.Sprintf("%x", sha256.Sum256(leaf.Raw)),
	})
}

 // prepareTLSHTTP persists a TLS-only proposal. Activation is intentionally
 // separate until the restart worker supports transactional recovery.
func (c *adminController) prepareTLSHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	var input struct {
		CertFile string `json:"tls_cert_file"`
		KeyFile string `json:"tls_key_file"`
		Fingerprint string `json:"fingerprint"`
	}
	if decodeV2(w, r, &input) != nil {
		v2Error(w, http.StatusBadRequest, "invalid_tls_payload")
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	cfg, _, err := LoadConfig(c.configPath)
	if err != nil {
		v2Error(w, http.StatusInternalServerError, "config_unavailable")
		return
	}
	if !cfg.Admin.Enabled || !cfg.Admin.HTTPS {
		v2Error(w, http.StatusConflict, "direct_tls_required")
		return
	}
	for _, path := range []string{input.CertFile, input.KeyFile} {
		if !filepath.IsAbs(path) {
			v2Error(w, http.StatusBadRequest, "invalid_tls_path")
			return
		}
		info, err := os.Stat(path)
		if err != nil || !info.Mode().IsRegular() || info.Size() > 1048576 {
			v2Error(w, http.StatusBadRequest, "tls_file_unavailable")
			return
		}
	}
	pair, err := tls.LoadX509KeyPair(input.CertFile, input.KeyFile)
	if err != nil || len(pair.Certificate) == 0 {
		v2Error(w, http.StatusBadRequest, "invalid_tls_certificate_or_key")
		return
	}
	leaf, err := x509.ParseCertificate(pair.Certificate[0])
	if err != nil {
		v2Error(w, http.StatusBadRequest, "invalid_tls_certificate_or_key")
		return
	}
	now := time.Now()
	if now.Before(leaf.NotBefore) || !now.Before(leaf.NotAfter) {
		v2Error(w, http.StatusBadRequest, "tls_certificate_outside_validity")
		return
	}
	fingerprint := fmt.Sprintf("%x", sha256.Sum256(leaf.Raw))
	if input.Fingerprint != fingerprint {
		v2Error(w, http.StatusConflict, "tls_fingerprint_changed")
		return
	}
	path := c.configPath + ".tls-prepared.json"
	var id [16]byte
	if _, err := rand.Read(id[:]); err != nil {
		v2Error(w, http.StatusInternalServerError, "tls_prepare_failed")
		return
	}
	tx := tlsTransaction{
		ID: hex.EncodeToString(id[:]), Previous: captureTLS(cfg.Admin),
		Next: tlsSettings{HTTPS: true, CertFile: input.CertFile, KeyFile: input.KeyFile},
		Fingerprint: fingerprint, Deadline: now.Add(tlsConfirmationTimeout),
	}
	if err := writeTLSTransaction(path, tx); err != nil {
		v2Error(w, http.StatusInternalServerError, "tls_prepare_failed")
		return
	}
	writeAdminJSON(w, http.StatusOK, map[string]any{"transaction_id": tx.ID, "fingerprint": fingerprint, "expires_at": tx.Deadline, "phase": "prepared"})
}

func (c *adminController) applyTLSHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	var input struct { ID string `json:"transaction_id"` }
	if decodeV2(w, r, &input) != nil || input.ID == "" {
		v2Error(w, http.StatusBadRequest, "invalid_tls_payload")
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.service.store.Path != managedStatePath || c.configPath != "/var/lib/portkeeper/config/config.yaml" {
		v2Error(w, http.StatusServiceUnavailable, "managed_updater_unavailable")
		return
	}
	active := c.configPath + ".tls-active.json"
	if _, err := os.Lstat(active); !os.IsNotExist(err) {
		v2Error(w, http.StatusConflict, "tls_transaction_in_progress")
		return
	}
	tx, err := readTLSTransaction(c.configPath + ".tls-prepared.json")
	if err != nil || tx.ID != input.ID || tx.expired(time.Now()) {
		v2Error(w, http.StatusConflict, "tls_transaction_invalid")
		return
	}
	cfg, _, err := LoadConfig(c.configPath)
	if err != nil || captureTLS(cfg.Admin) != tx.Previous {
		v2Error(w, http.StatusConflict, "tls_configuration_changed")
		return
	}
	status, err := readUpdateStatus(updateRoot)
	if err != nil {
		v2Error(w, http.StatusServiceUnavailable, "managed_updater_unavailable")
		return
	}
	switch status.Phase {
	case "queued", "checking", "installing", "recovering":
		v2Error(w, http.StatusConflict, "update_in_progress")
		return
	}
	tx.Deadline = time.Now().Add(tlsConfirmationTimeout)
	if err := writeTLSTransaction(active, tx); err != nil {
		v2Error(w, http.StatusInternalServerError, "tls_prepare_failed")
		return
	}
	requestPath := filepath.Join(updateRoot, "requests", "request")
	temp, err := os.CreateTemp(filepath.Dir(requestPath), ".request-*")
	if err == nil {
		defer os.Remove(temp.Name())
		_, err = temp.WriteString("tls-apply\n")
		err = errors.Join(err, temp.Sync(), temp.Close())
		if err == nil {
			err = os.Link(temp.Name(), requestPath)
		}
	}
	if err != nil {
		if removeErr := os.Remove(active); removeErr != nil {
			v2Error(w, http.StatusInternalServerError, "tls_journal_cleanup_failed")
			return
		}
		if os.IsExist(err) {
			v2Error(w, http.StatusConflict, "update_in_progress")
		} else {
			v2Error(w, http.StatusServiceUnavailable, "update_request_failed")
		}
		return
	}
	writeAdminJSON(w, http.StatusAccepted, map[string]any{"transaction_id": tx.ID, "phase": "queued", "expires_at": tx.Deadline})
}

func (c *adminController) confirmTLSHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	var input struct {
		ID string `json:"transaction_id"`
		Fingerprint string `json:"fingerprint"`
	}
	if decodeV2(w, r, &input) != nil || r.TLS == nil {
		v2Error(w, http.StatusBadRequest, "invalid_tls_payload")
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	active := c.configPath + ".tls-active.json"
	tx, err := readTLSTransaction(active)
	if os.IsNotExist(err) {
		// Recover a lost confirmation response only when the configured
		// certificate still matches the prepared transaction.
		prepared, readErr := readTLSTransaction(c.configPath + ".tls-prepared.json")
		cfg, _, cfgErr := LoadConfig(c.configPath)
		if readErr == nil && cfgErr == nil && prepared.ID == input.ID && prepared.Fingerprint == input.Fingerprint && captureTLS(cfg.Admin) == prepared.Next {
			writeAdminJSON(w, http.StatusOK, map[string]string{"phase":"confirmed","transaction_id":prepared.ID})
			return
		}
	}
	if err != nil || tx.ID != input.ID || tx.expired(time.Now()) || tx.Fingerprint != input.Fingerprint {
		v2Error(w, http.StatusConflict, "tls_transaction_invalid")
		return
	}
	cfg, _, err := LoadConfig(c.configPath)
	if err != nil || captureTLS(cfg.Admin) != tx.Next {
		v2Error(w, http.StatusConflict, "tls_configuration_changed")
		return
	}
	if err := os.Remove(active); err != nil {
		v2Error(w, http.StatusInternalServerError, "tls_confirm_failed")
		return
	}
	writeAdminJSON(w, http.StatusOK, map[string]string{"phase":"confirmed","transaction_id":tx.ID})
}

func (c *adminController) tlsStatusHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	var input struct { ID string `json:"transaction_id"` }
	if decodeV2(w, r, &input) != nil || input.ID == "" {
		v2Error(w, http.StatusBadRequest, "invalid_tls_payload")
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	tx, err := readTLSTransaction(c.configPath + ".tls-prepared.json")
	if err != nil || tx.ID != input.ID {
		v2Error(w, http.StatusConflict, "tls_transaction_invalid")
		return
	}
	phase := "pending"
	if _, err := os.Lstat(c.configPath + ".tls-active.json"); os.IsNotExist(err) {
		cfg, _, cfgErr := LoadConfig(c.configPath)
		if cfgErr == nil && captureTLS(cfg.Admin) == tx.Previous && tx.expired(time.Now()) {
			phase = "rolled_back"
		} else if cfgErr == nil && captureTLS(cfg.Admin) == tx.Next {
			phase = "confirmed"
		}
	}
	writeAdminJSON(w, http.StatusOK, map[string]string{"phase":phase,"transaction_id":tx.ID})
}
