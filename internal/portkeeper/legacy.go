package portkeeper

import (
	"encoding/json"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"
)

func (s *Server) legacyGrant(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	ip, err := requestIP(r, s.trustedProxies)
	if err != nil {
		http.Error(w, "invalid remote address", http.StatusBadRequest)
		return
	}
	event := AuditEvent{Method: "legacy", SourceIP: ip.String(), TargetIP: ip.String(), Result: "denied"}
	now := time.Now()
	if allowed, retry := s.limiter.Allow(ip.String(), now); !allowed {
		w.Header().Set("Retry-After", strconv.Itoa(retryAfterSeconds(retry)))
		http.Error(w, "rate limit exceeded", http.StatusTooManyRequests)
		return
	}

	guid := strings.Trim(r.URL.Path, "/")
	port, known := s.guidPorts[guid]
	if !known || strings.Contains(guid, "/") {
		if !now.Before(s.nextLegacyMissAudit) {
			s.nextLegacyMissAudit = now.Add(time.Second)
			event.Reason = "legacy_not_found"
			s.auditLocked(event)
		}
		http.NotFound(w, r)
		return
	}
	event.Port = port
	defer func() { s.auditLocked(event) }()
	if len(r.URL.RawQuery) > 256 {
		event.Reason = "invalid_query"
		http.Error(w, "invalid query", http.StatusBadRequest)
		return
	}
	params, err := url.ParseQuery(r.URL.RawQuery)
	ids := params["client_id"]
	if err != nil || len(ids) > 1 || (len(ids) == 1 && !safeID.MatchString(ids[0])) ||
		(len(params) != 0 && len(ids) == 0) || len(params) > 1 {
		event.Reason = "invalid_query"
		http.Error(w, "invalid query", http.StatusBadRequest)
		return
	}
	id := ""
	if len(ids) == 1 {
		id = ids[0]
		if _, isGUID := s.guidPorts[id]; !isGUID {
			event.Actor = id
		}
	}
	for _, rule := range s.rules {
		if rule.GUID != guid {
			continue
		}
		if rule.LegacyMode == "disabled" {
			event.Reason = "legacy_disabled"
			http.NotFound(w, r)
			return
		}
		if rule.LegacyMode == "required" && !slices.Contains(rule.LegacyClients, id) {
			event.Reason = "legacy_client_required"
			http.Error(w, "client ID required", http.StatusForbidden)
			return
		}
		break
	}

	entry, err := s.grantLocked(port, ip, s.ttl, "", false)
	if err != nil {
		event.Reason = "grant_operation_failed"
		http.Error(w, "failed to update access", http.StatusInternalServerError)
		return
	}
	event.Result = "ok"
	event.ExpiresAt = &entry.ExpiresAt
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(AccessResponse{Status: "ok", IP: ip.String(), Port: port, ExpiresIn: int64(retryAfterSeconds(time.Until(entry.ExpiresAt)))})
}
