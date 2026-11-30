package portkeeper

import (
	"crypto/subtle"
	"fmt"
	"io"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"
)

const automationGrantPrefix = "/api/v2/automation/grant/"
const digestNonceLimit = 4096

type digestNonce struct {
	Expires time.Time
	Target  string
	IP      string
}

func (s *Server) issueDigestLocked(w http.ResponseWriter, ip net.IP, target string, now time.Time) {
	for key, nonce := range s.digestNonces {
		if !nonce.Expires.After(now) {
			delete(s.digestNonces, key)
		}
	}
	if len(s.digestNonces) >= digestNonceLimit {
		w.Header().Set("Retry-After", "60")
		v2Error(w, http.StatusTooManyRequests, "challenge_capacity")
		return
	}
	nonce, err := randomID(24)
	if err != nil {
		v2Error(w, http.StatusInternalServerError, "challenge_failed")
		return
	}
	s.digestNonces[nonce] = digestNonce{Expires: now.Add(time.Minute), Target: target, IP: ip.String()}
	w.Header().Set("WWW-Authenticate", fmt.Sprintf(`Digest realm="%s", nonce="%s", algorithm=SHA-256, qop="auth", charset=UTF-8`, digestRealm, nonce))
	v2Error(w, http.StatusUnauthorized, "digest_required")
}

func (s *Server) digestGrant(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	id := strings.TrimPrefix(r.URL.Path, automationGrantPrefix)
	if !safeID.MatchString(id) || r.RequestURI != automationGrantPrefix+id {
		v2Error(w, http.StatusBadRequest, "invalid_target")
		return
	}
	if r.ContentLength != 0 || len(r.TransferEncoding) != 0 {
		v2Error(w, http.StatusBadRequest, "empty_body_required")
		return
	}
	if r.Body != nil {
		if _, err := r.Body.Read(make([]byte, 1)); err != io.EOF {
			v2Error(w, http.StatusBadRequest, "empty_body_required")
			return
		}
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if !requestHTTPS(r, s.trustedProxies) {
		v2Error(w, http.StatusForbidden, "https_required")
		return
	}
	ip, err := requestIP(r, s.trustedProxies)
	if err != nil {
		v2Error(w, http.StatusBadRequest, "invalid_source")
		return
	}
	now := time.Now()
	if allowed, retry := s.limiter.Allow(ip.String(), now); !allowed {
		w.Header().Set("Retry-After", strconv.Itoa(retryAfterSeconds(retry)))
		v2Error(w, http.StatusTooManyRequests, "rate_limited")
		return
	}
	values := r.Header.Values("Authorization")
	if len(values) == 0 {
		s.issueDigestLocked(w, ip, r.RequestURI, now)
		return
	}
	port := s.portByIDLocked(id)
	event := AuditEvent{Method: "digest", Port: port, SourceIP: ip.String(), TargetIP: ip.String(), Result: "denied", Reason: "invalid_digest"}
	defer func() { s.auditLocked(event) }()
	if len(values) != 1 {
		v2Error(w, http.StatusBadRequest, "invalid_authorization")
		return
	}
	parts, ok := parseDigest(values[0])
	if !ok || parts["realm"] != digestRealm || !strings.EqualFold(parts["algorithm"], "SHA-256") ||
		parts["qop"] != "auth" || parts["uri"] != r.RequestURI || parts["nc"] != "00000001" ||
		!safeID.MatchString(parts["username"]) || len(parts["cnonce"]) == 0 ||
		len(parts["cnonce"]) > 128 || len(parts["response"]) != 64 {
		v2Error(w, http.StatusBadRequest, "invalid_authorization")
		return
	}
	nonce, exists := s.digestNonces[parts["nonce"]]
	if !exists || !nonce.Expires.After(now) || nonce.Target != r.RequestURI || nonce.IP != ip.String() {
		s.issueDigestLocked(w, ip, r.RequestURI, now)
		return
	}
	registry, err := s.readAutomationLocked()
	if err != nil {
		event.Reason = "registry_unavailable"
		v2Error(w, http.StatusInternalServerError, event.Reason)
		return
	}
	client, exists := registry.Clients[parts["username"]]
	ha1 := client.HA1
	if ha1 == "" {
		ha1 = strings.Repeat("0", 64)
	}
	ha2 := sha256Hex(r.Method + ":" + r.RequestURI)
	expected := sha256Hex(strings.Join([]string{ha1, parts["nonce"], parts["nc"], parts["cnonce"], "auth", ha2}, ":"))
	proven := subtle.ConstantTimeCompare([]byte(expected), []byte(parts["response"])) == 1
	if !exists || client.Revoked || !proven {
		s.issueDigestLocked(w, ip, r.RequestURI, now)
		return
	}
	delete(s.digestNonces, parts["nonce"])
	event.Verified = true
	event.Actor = client.ID
	event.ActorName = client.Name
	if port == 0 || !slices.Contains(client.Ports, id) {
		event.Reason = "port_not_permitted"
		v2Error(w, http.StatusForbidden, event.Reason)
		return
	}
	entry, err := s.grantLocked(port, ip, s.ttl, "", false)
	if err != nil {
		event.Reason = "grant_operation_failed"
		v2Error(w, http.StatusInternalServerError, event.Reason)
		return
	}
	event.Result = "ok"
	event.Reason = ""
	event.ExpiresAt = &entry.ExpiresAt
	seen := now.UTC()
	client.LastActivity = &seen
	client.LastIP = ip.String()
	registry.Clients[client.ID] = client
	_ = s.writeAutomationLocked(registry)
	writeAdminJSON(w, http.StatusOK, map[string]any{
		"ip": entry.IP, "port": entry.Port, "expires_at": entry.ExpiresAt,
		"expires_in": int64(time.Until(entry.ExpiresAt).Seconds()),
	})
}

func parseDigest(header string) (map[string]string, bool) {
	if len(header) < 8 || len(header) > 4096 || !strings.EqualFold(header[:7], "Digest ") {
		return nil, false
	}
	raw := header[7:]
	parts := make(map[string]string)
	for raw != "" {
		raw = strings.TrimSpace(raw)
		key, value, found := strings.Cut(raw, "=")
		key = strings.TrimSpace(key)
		if !found || !safeID.MatchString(key) || len(parts) >= 16 {
			return nil, false
		}
		if _, duplicate := parts[key]; duplicate {
			return nil, false
		}
		value = strings.TrimSpace(value)
		if strings.HasPrefix(value, "\"") {
			closeQuote := strings.IndexByte(value[1:], '"')
			if closeQuote < 0 {
				return nil, false
			}
			parts[key] = value[1 : closeQuote+1]
			raw = strings.TrimSpace(value[closeQuote+2:])
		} else {
			first, tail, comma := strings.Cut(value, ",")
			parts[key] = strings.TrimSpace(first)
			raw = ""
			if comma {
				raw = "," + tail
			}
		}
		if strings.ContainsAny(parts[key], "\\\r\n\t") {
			return nil, false
		}
		if raw != "" {
			if raw[0] != ',' || len(raw) == 1 {
				return nil, false
			}
			raw = raw[1:]
		}
	}
	return parts, true
}
