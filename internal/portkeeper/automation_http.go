package portkeeper

import (
	"net/http"
	"strings"
)

type clientChange struct {
	Revision uint64   `json:"revision"`
	Name     string   `json:"name,omitempty"`
	Ports    []string `json:"ports,omitempty"`
}

func (s *Server) automationAdminHTTP(w http.ResponseWriter, r *http.Request, path []string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	registry, err := s.readAutomationLocked()
	if err != nil {
		v2Error(w, http.StatusInternalServerError, "registry_unavailable")
		return
	}
	if len(path) == 1 && r.Method == http.MethodGet {
		writeAdminJSON(w, http.StatusOK, map[string]any{"revision": registry.Revision, "clients": s.publicClientsLocked(registry)})
		return
	}

	var change clientChange
	if len(path) > 3 ||
		(r.Method != http.MethodPost && r.Method != http.MethodPut && r.Method != http.MethodDelete) ||
		decodeV2(w, r, &change) != nil {
		v2Error(w, http.StatusBadRequest, "invalid_client_change")
		return
	}
	if change.Revision != registry.Revision {
		v2Error(w, http.StatusConflict, "revision_conflict")
		return
	}
	client := automationCredential{}
	var secret string
	switch {
	case len(path) == 1 && r.Method == http.MethodPost:
		name, valid := clientName(change.Name)
		if !valid || !s.validatePortAssignmentsLocked(change.Ports) || len(registry.Clients) >= automationLimit {
			v2Error(w, http.StatusBadRequest, "invalid_client_change")
			return
		}
		id, randomErr := randomID(18)
		if randomErr != nil {
			v2Error(w, http.StatusInternalServerError, "random_unavailable")
			return
		}
		client = automationCredential{AutomationClient: AutomationClient{ID: id, Name: name, Ports: change.Ports}}
		client, secret, err = issueAutomationSecret(client)

	case len(path) >= 2 && safeID.MatchString(path[1]):
		client = registry.Clients[path[1]]
		if client.ID == "" || client.Revoked {
			v2Error(w, http.StatusNotFound, "client_not_found")
			return
		}
		switch {
		case len(path) == 2 && r.Method == http.MethodPut:
			name, valid := clientName(change.Name)
			if !valid || change.Ports == nil || !s.validatePortAssignmentsLocked(change.Ports) {
				v2Error(w, http.StatusBadRequest, "invalid_client_change")
				return
			}
			client.Name = name
			client.Ports = change.Ports
		case len(path) == 2 && r.Method == http.MethodDelete && change.Name == "" && change.Ports == nil:
			client.Revoked = true
			client.HA1 = ""
			client.Ports = nil
		case len(path) == 3 && path[2] == "rotate" && r.Method == http.MethodPost && change.Name == "" && change.Ports == nil:
			client, secret, err = issueAutomationSecret(client)
		default:
			v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
			return
		}
	default:
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}

	if err != nil {
		v2Error(w, http.StatusInternalServerError, "secret_generation_failed")
		return
	}
	registry.Clients[client.ID] = client
	registry.Revision++
	if err := s.writeAutomationLocked(registry); err != nil {
		v2Error(w, http.StatusInternalServerError, "registry_write_failed")
		return
	}
	result := map[string]any{"revision": registry.Revision, "client": s.publicClientLocked(client)}
	if secret != "" {
		result["secret"] = secret
	}
	writeAdminJSON(w, http.StatusOK, result)
}

func (s *Server) portClientsHTTP(w http.ResponseWriter, r *http.Request, portID string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.portByIDLocked(portID) == 0 {
		v2Error(w, http.StatusNotFound, "port_not_found")
		return
	}
	registry, err := s.readAutomationLocked()
	if err != nil {
		v2Error(w, http.StatusInternalServerError, "registry_unavailable")
		return
	}
	switch r.Method {
	case http.MethodPut:
		var change struct {
			Revision uint64   `json:"revision"`
			Clients  []string `json:"clients"`
		}
		if decodeV2(w, r, &change) != nil || change.Clients == nil {
			v2Error(w, http.StatusBadRequest, "invalid_assignments")
			return
		}
		if change.Revision != registry.Revision {
			v2Error(w, http.StatusConflict, "revision_conflict")
			return
		}
		if !s.replacePortClientsLocked(registry, portID, change.Clients) {
			v2Error(w, http.StatusBadRequest, "invalid_assignments")
			return
		}
		registry.Revision++
		if err := s.writeAutomationLocked(registry); err != nil {
			v2Error(w, http.StatusInternalServerError, "registry_write_failed")
			return
		}
	case http.MethodGet:
	default:
		v2Error(w, http.StatusMethodNotAllowed, "method_not_allowed")
		return
	}
	writeAdminJSON(w, http.StatusOK, map[string]any{"revision": registry.Revision, "clients": s.publicClientsLocked(registry)})
}

func adminSegments(r *http.Request, prefix string) []string {
	if r.URL.RawPath != "" || !strings.HasPrefix(r.URL.Path, prefix) {
		return nil
	}
	path := strings.Split(strings.TrimPrefix(r.URL.Path, prefix), "/")
	for _, segment := range path {
		if !safeID.MatchString(segment) {
			return nil
		}
	}
	return path
}

// A staged relationship is inert until the new port ID is configured. If a
// process exits during creation, an ID that never reached config stays inert.
func (s *Server) stagePortClients(port string, revision uint64, clients []string) (int, string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	registry, err := s.readAutomationLocked()
	if err != nil {
		return http.StatusInternalServerError, "registry_unavailable"
	}
	if registry.Revision != revision {
		return http.StatusConflict, "revision_conflict"
	}
	if !s.replacePortClientsLocked(registry, port, clients) {
		return http.StatusBadRequest, "invalid_assignments"
	}
	registry.Revision++
	if err := s.writeAutomationLocked(registry); err != nil {
		return http.StatusInternalServerError, "registry_write_failed"
	}
	return http.StatusOK, ""
}

func (s *Server) unstagePortClients(port string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	registry, err := s.readAutomationLocked()
	if err != nil {
		return
	}
	s.replacePortClientsLocked(registry, port, nil)
	registry.Revision++
	_ = s.writeAutomationLocked(registry)
}
