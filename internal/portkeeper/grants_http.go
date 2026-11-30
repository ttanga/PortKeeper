package portkeeper

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
)

func decodeV2(w http.ResponseWriter, r *http.Request, value any) error {
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(value); err != nil {
		return err
	}
	if decoder.Decode(new(any)) != io.EOF {
		return errors.New("request must contain a single JSON object")
	}
	return nil
}

func v2Error(w http.ResponseWriter, status int, code string) {
	writeAdminJSON(w, status, map[string]string{"error": code})
}

func (s *Server) manualGrantHTTP(w http.ResponseWriter, r *http.Request, actor string, port uint16, action string) {
	if r.URL.RawQuery != "" || r.URL.ForceQuery {
		v2Error(w, http.StatusBadRequest, "invalid_query")
		return
	}
	input := ManualGrantInput{}
	if r.Method == http.MethodPost || r.Method == http.MethodDelete {
		if err := decodeV2(w, r, &input); err != nil {
			v2Error(w, http.StatusBadRequest, "invalid_input")
			return
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	source, err := requestIP(r, s.trustedProxies)
	if err != nil {
		v2Error(w, http.StatusBadRequest, "invalid_source")
		return
	}
	if !s.configuredPortLocked(port) {
		v2Error(w, http.StatusNotFound, "port_not_found")
		return
	}

	var entry AccessState
	switch {
	case r.Method == http.MethodGet && action == "":
		writeAdminJSON(w, http.StatusOK, map[string]any{"entries": s.listGrantsLocked(port), "max_ttl_seconds": int64(maxManualTTL.Seconds())})
		return
	case r.Method == http.MethodPost && (action == "" || action == "renew"):
		entry, err = s.manualGrantLocked(port, input, action == "renew")
	case r.Method == http.MethodDelete && action == "":
		if input.TTLSeconds != 0 || input.Comment != nil {
			err = errGrantInput
		} else {
			entry, err = s.revokeGrantLocked(port, input.IP)
		}
		action = "revoke"
	default:
		w.Header().Set("Allow", "GET, POST, DELETE")
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}

	if action == "" {
		action = "grant"
	}
	event := AuditEvent{Method: "manual_" + action, Actor: actor, Verified: true, SourceIP: source.String(), Port: port, Result: "denied"}
	s.manualAuditIdentity(&event, r)
	if ip, parseErr := parseGrantIP(input.IP); parseErr == nil {
		event.TargetIP = ip.String()
	}
	switch {
	case err == nil:
		event.Result = "ok"
		event.ExpiresAt = &entry.ExpiresAt
		event.Comment = entry.Comment
		s.auditLocked(event)
		writeAdminJSON(w, http.StatusOK, entry)
		return
	case errors.Is(err, errGrantInput):
		event.Reason = "invalid_input"
		v2Error(w, http.StatusBadRequest, event.Reason)
	case errors.Is(err, errGrantMissing):
		event.Reason = "grant_not_found"
		v2Error(w, http.StatusNotFound, event.Reason)
	default:
		event.Reason = "grant_operation_failed"
		v2Error(w, http.StatusInternalServerError, event.Reason)
	}
	s.auditLocked(event)
}
