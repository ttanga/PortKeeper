package portkeeper

import (
	"encoding/json"
	"fmt"

	"gopkg.in/yaml.v3"
	"os"
	"time"
)

// tlsSettings deliberately excludes listener, access and firewall settings.
type tlsSettings struct {
	HTTPS bool `json:"https"`
	CertFile string `json:"tls_cert_file"`
	KeyFile string `json:"tls_key_file"`
}

func captureTLS(admin AdminConfig) tlsSettings {
	return tlsSettings{admin.HTTPS, admin.TLSCertFile, admin.TLSKeyFile}
}

func (settings tlsSettings) apply(admin *AdminConfig) {
	admin.HTTPS = settings.HTTPS
	admin.TLSCertFile = settings.CertFile
	admin.TLSKeyFile = settings.KeyFile
}

const tlsConfirmationTimeout = 120 * time.Second

type tlsTransaction struct {
	ID string `json:"id"`
	Previous tlsSettings `json:"previous"`
	Next tlsSettings `json:"next"`
	Fingerprint string `json:"fingerprint"`
	Deadline time.Time `json:"deadline"`
}

func (tx tlsTransaction) expired(now time.Time) bool {
	return !now.Before(tx.Deadline)
}

func readTLSTransaction(path string) (tlsTransaction, error) {
	var tx tlsTransaction
	data, err := os.ReadFile(path)
	if err != nil {
		return tx, err
	}
	err = json.Unmarshal(data, &tx)
	return tx, err
}

func writeTLSTransaction(path string, tx tlsTransaction) error {
	data, err := json.Marshal(tx)
	if err != nil {
		return err
	}
	return atomicWrite(path, data, 0600)
}

// replaceTLSConfig is used with the service stopped and the worker lock held.
// Compare the current TLS fields before changing them; unrelated settings
// are read from the current configuration, never from a historical backup.
func replaceTLSConfig(path string, expected, replacement tlsSettings) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	var doc yaml.Node
	if err := yaml.Unmarshal(data, &doc); err != nil {
		return err
	}
	var cfg Config
	if err := doc.Decode(&cfg); err != nil {
		return err
	}
	current := captureTLS(cfg.Admin)
	if current == replacement {
		return nil
	}
	if current != expected {
		return fmt.Errorf("TLS configuration changed outside transaction")
	}
	if len(doc.Content) != 1 || doc.Content[0].Kind != yaml.MappingNode {
		return fmt.Errorf("invalid configuration document")
	}
	root := doc.Content[0]
	var admin *yaml.Node
	for i := 0; i < len(root.Content); i += 2 {
		if root.Content[i].Value == "admin" {
			admin = root.Content[i+1]
		}
	}
	if admin == nil || admin.Kind != yaml.MappingNode {
		return fmt.Errorf("invalid admin configuration")
	}
	for _, field := range []struct {
		key string
		value any
	}{
		{"https", replacement.HTTPS},
		{"tls_cert_file", replacement.CertFile},
		{"tls_key_file", replacement.KeyFile},
	} {
		var node yaml.Node
		if err := node.Encode(field.value); err != nil {
			return err
		}
		found := false
		for i := 0; i < len(admin.Content); i += 2 {
			if admin.Content[i].Value == field.key {
				admin.Content[i+1] = &node
				found = true
				break
			}
		}
		if !found {
			admin.Content = append(admin.Content, &yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Value: field.key}, &node)
		}
	}
	encoded, err := yaml.Marshal(&doc)
	if err != nil {
		return err
	}
	return atomicWrite(path, encoded, 0640)
}
