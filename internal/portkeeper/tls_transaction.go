package portkeeper

import (
	"encoding/json"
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
