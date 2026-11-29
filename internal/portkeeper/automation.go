package portkeeper

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"slices"
	"sort"
	"strings"
	"time"
	"unicode"
)

const digestRealm = "PortKeeper"
const automationLimit = 512

type AutomationClient struct {
	ID           string     `json:"id"`
	Name         string     `json:"name"`
	Ports        []string   `json:"ports"`
	Revoked      bool       `json:"revoked"`
	LastActivity *time.Time `json:"last_activity,omitempty"`
	LastIP       string     `json:"last_ip,omitempty"`
}

type automationCredential struct {
	AutomationClient
	HA1 string `json:"ha1"`
}

type automationRegistry struct {
	Version  int                             `json:"version"`
	Revision uint64                          `json:"revision"`
	Clients  map[string]automationCredential `json:"clients"`
}

func sha256Hex(value string) string {
	sum := sha256.Sum256([]byte(value))
	return hex.EncodeToString(sum[:])
}

func (s *Server) readAutomationLocked() (automationRegistry, error) {
	registry := automationRegistry{Version: 1, Revision: 1, Clients: make(map[string]automationCredential)}
	err := readPrivateJSON(s.store.Path+".automation-v2.json", &registry)
	if os.IsNotExist(err) {
		return registry, nil
	}
	if err == nil && (registry.Version != 1 || registry.Clients == nil || registry.Revision == 0) {
		err = errors.New("unsupported automation registry")
	}
	return registry, err
}

func (s *Server) writeAutomationLocked(registry automationRegistry) error {
	return writePrivateJSON(s.store.Path+".automation-v2.json", registry)
}

func (s *Server) portByIDLocked(id string) uint16 {
	for _, rule := range s.rules {
		if rule.PortID == id {
			return rule.Port
		}
	}
	return 0
}

func (s *Server) validatePortAssignmentsLocked(ports []string) bool {
	if len(ports) > 1024 {
		return false
	}
	seen := make(map[string]bool, len(ports))
	for _, id := range ports {
		if seen[id] || s.portByIDLocked(id) == 0 {
			return false
		}
		seen[id] = true
	}
	return true
}

func clientName(raw string) (string, bool) {
	name := strings.TrimSpace(raw)
	return name, name != "" && len(name) <= 120 && !strings.ContainsFunc(raw, unicode.IsControl)
}

func (s *Server) publicClientLocked(client automationCredential) AutomationClient {
	result := client.AutomationClient
	result.Ports = make([]string, 0, len(client.Ports))
	for _, id := range client.Ports {
		if s.portByIDLocked(id) != 0 {
			result.Ports = append(result.Ports, id)
		}
	}
	return result
}

func (s *Server) publicClientsLocked(registry automationRegistry) []AutomationClient {
	clients := make([]AutomationClient, 0, len(registry.Clients))
	for _, client := range registry.Clients {
		clients = append(clients, s.publicClientLocked(client))
	}
	sort.Slice(clients, func(i, j int) bool { return clients[i].ID < clients[j].ID })
	return clients
}

func issueAutomationSecret(client automationCredential) (automationCredential, string, error) {
	secret, err := randomID(32)
	if err != nil {
		return client, "", err
	}
	client.HA1 = sha256Hex(client.ID + ":" + digestRealm + ":" + secret)
	return client, secret, nil
}

func (s *Server) replacePortClientsLocked(registry automationRegistry, portID string, clients []string) bool {
	selected := make(map[string]bool, len(clients))
	for _, id := range clients {
		client, exists := registry.Clients[id]
		if !exists || client.Revoked || selected[id] {
			return false
		}
		selected[id] = true
	}
	for id, client := range registry.Clients {
		position := slices.Index(client.Ports, portID)
		switch {
		case selected[id] && position < 0:
			client.Ports = append(client.Ports, portID)
		case !selected[id] && position >= 0:
			client.Ports = slices.Delete(client.Ports, position, position+1)
		}
		registry.Clients[id] = client
	}
	return true
}
