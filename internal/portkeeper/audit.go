package portkeeper

import (
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"strings"
	"unicode"
	"os"
	"path/filepath"
	"time"
)

const (
	auditMaxEntries = 2048
	auditRetention  = 30 * 24 * time.Hour
)

type AuditEvent struct {
	Time      time.Time  `json:"time"`
	Method    string     `json:"method"`
	Actor     string     `json:"actor,omitempty"`
	ActorName string     `json:"actor_name,omitempty"`
	ClientInfo string    `json:"client_info,omitempty"`
	Verified  bool       `json:"verified"`
	SourceIP  string     `json:"source_ip,omitempty"`
	TargetIP  string     `json:"target_ip,omitempty"`
	Port      uint16     `json:"port,omitempty"`
	ExpiresAt *time.Time `json:"expires_at,omitempty"`
	Comment   string     `json:"comment,omitempty"`
	Result    string     `json:"result"`
	Reason    string     `json:"reason,omitempty"`
}

func (s *Server) manualAuditIdentity(event *AuditEvent, r *http.Request) {
	if registry, err := readDevices(s.store.Path); err == nil {
		event.ActorName = registry.Devices[event.Actor].Name
	}
	info := strings.Map(func(c rune) rune {
		if unicode.IsControl(c) { return -1 }
		return c
	}, r.UserAgent())
	runes := []rune(info)
	if len(runes) > 300 { runes = runes[:300] }
	event.ClientInfo = string(runes)
}

func (s *Server) auditLocked(event AuditEvent) {
	if s.store.Path == "" {
		return
	}
	event.Time = time.Now().UTC()
	events, err := s.readAuditLocked()
	if err == nil {
		events = append(events, event)
		if len(events) > auditMaxEntries {
			events = events[len(events)-auditMaxEntries:]
		}
		err = writePrivateJSON(s.store.Path+".audit-v2.json", events)
	}
	if err != nil {
		log.Print("PortKeeper could not persist an audit event")
	}
}

func (s *Server) readAuditLocked() ([]AuditEvent, error) {
	var events []AuditEvent
	if err := readPrivateJSON(s.store.Path+".audit-v2.json", &events); err != nil && !os.IsNotExist(err) {
		return nil, err
	}
	active := make([]AuditEvent, 0, len(events))
	cutoff := time.Now().Add(-auditRetention)
	for _, event := range events {
		if event.Time.After(cutoff) {
			active = append(active, event)
		}
	}
	return active, nil
}

func readPrivateJSON(path string, target any) error {
	bytes, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	if err := json.Unmarshal(bytes, target); err != nil {
		return fmt.Errorf("decode private data")
	}
	return nil
}

func writePrivateJSON(path string, value any) error {
	bytes, err := json.Marshal(value)
	if err != nil {
		return err
	}
	return atomicWrite(path, bytes, 0600)
}

func atomicWrite(path string, data []byte, mode os.FileMode) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0750); err != nil {
		return err
	}
	file, err := os.CreateTemp(dir, ".portkeeper-*")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	defer file.Close()
	if err := file.Chmod(mode); err != nil {
		return err
	}
	if _, err := file.Write(data); err != nil {
		return err
	}
	if err := file.Sync(); err != nil {
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}
