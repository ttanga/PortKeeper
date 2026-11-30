package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"math/big"
	"net"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/ttanga/PortKeeper/internal/portkeeper"
	"gopkg.in/yaml.v3"
)

const bootstrapConfig = "/var/lib/portkeeper/config/config.yaml"
const bootstrapTLS = "/etc/portkeeper/bootstrap-tls"

func configureBootstrap(configPath string, cfg portkeeper.Config, host, listenPort string) error {
	if os.Geteuid() != 0 || configPath != bootstrapConfig || cfg.Version != 2 || cfg.Admin.HTTPS ||
		!cfg.Admin.Enabled {
		return errors.New("bootstrap TLS requires a managed installation with HTTPS not yet configured")
	}
	ip := net.ParseIP(host)
	if ip == nil && !validDNSHost(host) {
		return errors.New("invalid HTTPS host")
	}
	port, err := strconv.ParseUint(listenPort, 10, 16)
	if err != nil || port == 0 {
		return errors.New("invalid admin HTTPS port")
	}
	group, err := user.LookupGroup("portkeeper")
	if err != nil {
		return err
	}
	gid, err := strconv.Atoi(group.Gid)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(bootstrapTLS), 0755); err != nil {
		return err
	}
	if _, err := os.Lstat(bootstrapTLS); err == nil {
		return errors.New("bootstrap TLS directory already exists; refusing to replace certificate material")
	} else if !os.IsNotExist(err) {
		return err
	}
	if err := os.Mkdir(bootstrapTLS, 0750); err != nil {
		return errors.New("could not create bootstrap TLS directory")
	}
	// Mkdir and WriteFile apply the process umask. The installer runs with
	// umask 077, so explicitly restore the intended group-readable modes.
	if err := os.Chmod(bootstrapTLS, 0750); err != nil {
		_ = os.Remove(bootstrapTLS)
		return errors.New("could not set bootstrap TLS directory permissions")
	}
	success := false
	defer func() {
		if !success {
			_ = os.Remove(filepath.Join(bootstrapTLS, "cert.pem"))
			_ = os.Remove(filepath.Join(bootstrapTLS, "key.pem"))
			_ = os.Remove(bootstrapTLS)
		}
	}()
	if err := os.Chown(bootstrapTLS, 0, gid); err != nil {
		return err
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return err
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		return err
	}
	now := time.Now()
	cert := &x509.Certificate{
		SerialNumber: serial, Subject: pkix.Name{CommonName: host},
		NotBefore: now.Add(-5 * time.Minute), NotAfter: now.AddDate(1, 0, 0),
		KeyUsage:              x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
	}
	if ip != nil {
		cert.IPAddresses = []net.IP{ip}
	} else {
		cert.DNSNames = []string{host}
	}
	certDER, err := x509.CreateCertificate(rand.Reader, cert, cert, &key.PublicKey, key)
	if err != nil {
		return err
	}
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		return err
	}
	cfg.Admin.TLSCertFile = filepath.Join(bootstrapTLS, "cert.pem")
	cfg.Admin.TLSKeyFile = filepath.Join(bootstrapTLS, "key.pem")
	cfg.Admin.HTTPS = true
	cfg.Admin.ListenAddr = net.JoinHostPort("", listenPort)
	cfg, _, err = portkeeper.ValidateConfig(cfg)
	if err != nil {
		return err
	}
	for path, data := range map[string][]byte{
		cfg.Admin.TLSCertFile: pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: certDER}),
		cfg.Admin.TLSKeyFile:  pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER}),
	} {
		if err := os.WriteFile(path, data, 0640); err != nil {
			return err
		}
		// WriteFile also applies umask 077 (resulting in 0600); explicitly
		// set 0640 before assigning root:portkeeper ownership.
		if err := os.Chmod(path, 0640); err != nil {
			return errors.New("could not set bootstrap TLS file permissions")
		}
		if err := os.Chown(path, 0, gid); err != nil {
			return err
		}
	}
	data, err := yaml.Marshal(cfg)
	if err != nil {
		return err
	}
	// The config directory is writable by the service. Replace the config as
	// that user so a tampered directory cannot redirect a privileged write.
	const writeConfig = `
set -eu
target=$1
tmp=$(mktemp "${target%/*}/.bootstrap.XXXXXXXX")
trap 'rm -f -- "$tmp"' EXIT
cat > "$tmp"
chmod 0640 "$tmp"
mv -fT -- "$tmp" "$target"
`
	command := exec.Command("runuser", "-u", "portkeeper", "--", "/bin/sh", "-c", writeConfig, "portkeeper-bootstrap", configPath)
	command.Stdin = bytes.NewReader(data)
	if err := command.Run(); err != nil {
		return errors.New("could not replace the fresh managed bootstrap configuration")
	}
	success = true
	return nil
}

func validDNSHost(host string) bool {
	if len(host) > 253 || host == "" {
		return false
	}
	for _, label := range strings.Split(host, ".") {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, r := range label {
			if !(r == '-' || r >= 'A' && r <= 'Z' || r >= 'a' && r <= 'z' || r >= '0' && r <= '9') {
				return false
			}
		}
	}
	return true
}
