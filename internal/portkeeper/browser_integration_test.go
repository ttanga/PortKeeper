package portkeeper

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"net"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"

	"gopkg.in/yaml.v3"
)

func TestReactBrowserIntegration(t *testing.T) {
	chrome := os.Getenv("PORTKEEPER_TEST_CHROME")
	if chrome == "" {
		t.Skip("set PORTKEEPER_TEST_CHROME to a local Chromium executable")
	}

	dir := t.TempDir()
	cfg, ttl, err := ValidateConfig(Config{
		ListenAddr: "127.0.0.1:8787", PublicBaseURL: "https://automation.example.test",
		DefaultTTL: "6h", StateFile: filepath.Join(dir, "state.json"),
		Access: []AccessRule{{Port: 443, GUID: "browser-test-alias"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	data, err := yaml.Marshal(cfg)
	if err != nil {
		t.Fatal(err)
	}
	configPath := filepath.Join(dir, "config.yaml")
	if err := os.WriteFile(configPath, data, 0600); err != nil {
		t.Fatal(err)
	}
	credentials := filepath.Join(dir, "admin.json")
	salt := []byte("browser test salt")
	if err := writePrivateJSON(credentials, adminCredentials{
		Username: "admin", Salt: hex.EncodeToString(salt),
		PasswordHash:  hex.EncodeToString(derivePassword([]byte("local-browser-fixture"), salt, passwordIterations)),
		SessionSecret: base64.RawURLEncoding.EncodeToString(make([]byte, 32)),
	}); err != nil {
		t.Fatal(err)
	}
	service := NewServer(cfg, ttl, noFirewall(), StateStore{Path: cfg.StateFile}, nil)
	handler, err := newAdminHandler(configPath, service, credentials)
	if err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewUnstartedServer(handler)
	server.Listener = listener
	server.StartTLS()
	defer server.Close()

	fingerprint := sha256.Sum256(server.Certificate().RawSubjectPublicKeyInfo)
	command := exec.Command("npm", "test")
	command.Dir = "../../web/admin"
	command.Env = append(os.Environ(),
		"PORTKEEPER_TEST_ORIGIN="+server.URL,
		"PORTKEEPER_TEST_SPKI="+base64.StdEncoding.EncodeToString(fingerprint[:]),
	)
	command.WaitDelay = time.Second
	output, err := command.CombinedOutput()
	t.Log(string(output))
	if err != nil {
		t.Fatal(err)
	}
}
