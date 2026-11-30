package portkeeper

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

func v2Fixture(t *testing.T, fw Firewall) (*Server, Config) {
	t.Helper()
	cfg := Config{
		RateLimitRequests: 500, RateLimitWindow: "1m",
		StateFile: filepath.Join(t.TempDir(), "state.json"),
		Access:    []AccessRule{{Port: 443, GUID: "fixture-alias-one"}, {Port: 443, GUID: "fixture-alias-two"}, {Port: 2222, GUID: "fixture-alias-three"}},
	}
	return NewServer(cfg, 24*time.Hour, fw, StateStore{Path: cfg.StateFile}, nil), cfg
}

func noFirewall() Firewall {
	return Firewall{runCommand: func(string, ...string) error { return nil }}
}

func tlsRequest(method, path, body string) *http.Request {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	r.TLS = &tls.ConnectionState{}
	return r
}

func dispatch(handler http.Handler, r *http.Request) *httptest.ResponseRecorder {
	w := httptest.NewRecorder()
	handler.ServeHTTP(w, r)
	return w
}

func expectCode(t *testing.T, handler http.Handler, r *http.Request, status int) *httptest.ResponseRecorder {
	t.Helper()
	w := dispatch(handler, r)
	if w.Code != status {
		t.Fatalf("%s: got HTTP %d, want %d (%s)", r.Method, w.Code, status, w.Body.String())
	}
	return w
}

func TestManualGrantLifecycleAndLegacyIsolation(t *testing.T) {
	var commands []string
	s, cfg := v2Fixture(t, Firewall{runCommand: func(name string, args ...string) error {
		commands = append(commands, strings.Join(append([]string{name}, args...), " "))
		return nil
	}})
	cfg.Access[0].AllowedNetworks = []string{"192.0.2.0/24"}
	cfg.Access[1].AllowedNetworks = []string{"2001:db8::/64"}
	if err := s.ApplyConfig(cfg, 24*time.Hour); err != nil {
		t.Fatal(err)
	}
	c := &adminController{service: s}
	handler := c.v2Browser("browser:fixture")
	grant := func(method, suffix, body string) *http.Request {
		r := tlsRequest(method, "/api/v2/browser/grants/443"+suffix, body)
		r.Header.Set("Origin", "https://example.com")
		r.Header.Set("X-PortKeeper-Request", "1")
		return r
	}
	badOrigin := grant("POST", "", `{"ip":"192.0.2.9"}`)
	badOrigin.Header.Set("Origin", "https://wrong.example")
	expectCode(t, handler, badOrigin, 403)

	first := expectCode(t, handler, grant("POST", "", `{"ip":"192.0.2.9","comment":"Fixture"}`), 200)
	var entry AccessState
	if err := json.Unmarshal(first.Body.Bytes(), &entry); err != nil || !entry.Manual || entry.Comment != "Fixture" {
		t.Fatalf("manual entry: %+v %v", entry, err)
	}
	renew := expectCode(t, handler, grant("POST", "/renew", `{"ip":"::ffff:192.0.2.9","ttl_seconds":1}`), 200)
	var after AccessState
	if err := json.Unmarshal(renew.Body.Bytes(), &after); err != nil || !after.ExpiresAt.Equal(entry.ExpiresAt) {
		t.Fatalf("renew shortened expiry: %+v %v", after, err)
	}
	expectCode(t, handler, grant("POST", "", `{"ip":"2001:db8::abcd","ttl_seconds":60}`), 200)
	expectCode(t, handler, grant("POST", "", `{"ip":"192.0.2.10","ttl_seconds":31536000}`), 200)
	for _, body := range []string{
		`{"ip":"192.0.2.0/24"}`, `{"ip":"0.0.0.0"}`, `{"ip":"ff02::1"}`, `{"ip":"fe80::1%en0"}`,
		`{"ip":"255.255.255.255"}`, `{"ip":"192.0.2.9","ttl_seconds":31536001}`,
		`{"ip":"192.0.2.9","ttl_seconds":-1}`, `{"ip":"192.0.2.9","comment":"line\nfeed"}`,
	} {
		expectCode(t, handler, grant("POST", "", body), 400)
	}
	expectCode(t, s, tlsRequest("GET", "/fixture-alias-one?ip=192.0.2.1&ttl=1", ""), 400)
	expectCode(t, s, tlsRequest("GET", "/fixture-alias-one?client_id=a&client_id=b", ""), 400)
	expectCode(t, s, tlsRequest("GET", "/fixture-alias-two", ""), 200)
	loaded, err := (StateStore{Path: cfg.StateFile}).Load()
	if err != nil || len(loaded) != 3 {
		t.Fatalf("persisted grants: %v %v", loaded, err)
	}
	restarted := NewServer(cfg, 24*time.Hour, noFirewall(), StateStore{Path: cfg.StateFile}, loaded)
	if entries := restarted.CurrentIPAccess(net.ParseIP("2001:db8::abcd")); len(entries) != 1 {
		t.Fatalf("missing IPv6 grant after restart: %v", entries)
	}
	commands = nil
	expectCode(t, handler, grant("DELETE", "", `{"ip":"192.0.2.9"}`), 200)
	if len(commands) != 1 || commands[0] != "ipset del pk_443_v4 192.0.2.9 -exist" {
		t.Fatalf("revoke touched rules beyond the temporary pair: %v", commands)
	}
	expectCode(t, handler, grant("POST", "/renew", `{"ip":"192.0.2.9"}`), 404)
	events, err := s.readAuditLocked()
	if err != nil || len(events) == 0 {
		t.Fatalf("audit: %v", err)
	}
	event := events[0]
	if event.Actor != "browser:fixture" || !event.Verified || event.SourceIP != "192.0.2.1" || event.TargetIP != "192.0.2.9" ||
		event.Comment != "Fixture" || event.ExpiresAt == nil {
		t.Fatalf("grant audit: %+v", event)
	}
}

func TestGrantPersistenceFailureRollsBack(t *testing.T) {
	var commands []string
	s, _ := v2Fixture(t, Firewall{runCommand: func(name string, args ...string) error {
		commands = append(commands, strings.Join(append([]string{name}, args...), " "))
		return nil
	}})
	ip := net.ParseIP("192.0.2.5")
	entry, err := s.grantLocked(443, ip, time.Hour, "fixture", true)
	if err != nil {
		t.Fatal(err)
	}
	s.store.Path = t.TempDir() // A rename over the directory fails.
	commands = nil
	if _, err := s.revokeGrantLocked(443, ip.String()); err == nil || s.entries[stateKey(443, ip.String())] != entry {
		t.Fatal("failed revoke did not restore state")
	}
	if len(commands) != 2 || !strings.HasPrefix(commands[1], "ipset add pk_443_v4 192.0.2.5") {
		t.Fatalf("failed revoke did not restore firewall: %v", commands)
	}
	ip2 := net.ParseIP("2001:db8::5")
	commands = nil
	if _, err := s.grantLocked(443, ip2, time.Hour, "", true); err == nil || s.entries[stateKey(443, ip2.String())].IP != "" {
		t.Fatal("failed creation did not remove temporary state")
	}
	if len(commands) != 2 || commands[1] != "ipset del pk_443_v6 2001:db8::5 -exist" {
		t.Fatalf("failed creation did not remove temporary firewall grant: %v", commands)
	}
}

func fixtureCredential(t *testing.T, s *Server) (string, string) {
	t.Helper()
	id := "fixture-client"
	credential, secret, err := issueAutomationSecret(automationCredential{
		AutomationClient: AutomationClient{ID: id, Name: "Fixture", Ports: []string{"tcp-443"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := s.writeAutomationLocked(automationRegistry{Version: 1, Revision: 1, Clients: map[string]automationCredential{id: credential}}); err != nil {
		t.Fatal(err)
	}
	return id, secret
}

func digestRequest(t *testing.T, s *Server, path, id, secret string) *http.Request {
	t.Helper()
	w := expectCode(t, s, tlsRequest("POST", path, ""), 401)
	raw := w.Header().Get("WWW-Authenticate")
	parts, ok := parseDigest(raw)
	if !ok || parts["algorithm"] != "SHA-256" {
		t.Fatalf("bad digest challenge: %s", raw)
	}
	cnonce := "fixture-cnonce"
	ha1 := sha256Hex(id + ":" + digestRealm + ":" + secret)
	ha2 := sha256Hex("POST:" + path)
	proof := sha256Hex(strings.Join([]string{ha1, parts["nonce"], "00000001", cnonce, "auth", ha2}, ":"))
	header := `Digest username="` + id + `", realm="` + digestRealm + `", nonce="` + parts["nonce"] + `", uri="` + path +
		`", algorithm=SHA-256, response="` + proof + `", qop=auth, nc=00000001, cnonce="` + cnonce + `"`
	r := tlsRequest("POST", path, "")
	r.Header.Set("Authorization", header)
	return r
}

func TestDigestReplayPermissionsAndInputs(t *testing.T) {
	s, cfg := v2Fixture(t, noFirewall())
	id, secret := fixtureCredential(t, s)
	target := automationGrantPrefix + "tcp-443"
	r := digestRequest(t, s, target, id, secret)
	var group sync.WaitGroup
	codes := make(chan int, 2)
	for i := 0; i < 2; i++ {
		group.Add(1)
		go func() {
			defer group.Done()
			copy := tlsRequest("POST", target, "")
			copy.Header = r.Header.Clone()
			codes <- dispatch(s, copy).Code
		}()
	}
	group.Wait()
	a, b := <-codes, <-codes
	if a+b != 200+401 {
		t.Fatalf("concurrent replay statuses: %d, %d", a, b)
	}
	expectCode(t, s, digestRequest(t, s, automationGrantPrefix+"tcp-2222", id, secret), 403)
	expectCode(t, s, digestRequest(t, s, target, id, "wrong-secret"), 401)
	expectCode(t, s, tlsRequest("GET", target, ""), 405)
	expectCode(t, s, tlsRequest("POST", target+"?ip=192.0.2.9", ""), 400)
	expectCode(t, s, tlsRequest("POST", target, `{"ttl_seconds":1}`), 400)
	md5 := digestRequest(t, s, target, id, secret)
	md5.Header.Set("Authorization", strings.Replace(md5.Header.Get("Authorization"), "SHA-256", "MD5", 1))
	expectCode(t, s, md5, 400)
	changed := digestRequest(t, s, target, id, secret)
	changed.URL.Path, changed.RequestURI = automationGrantPrefix+"tcp-2222", automationGrantPrefix+"tcp-2222"
	expectCode(t, s, changed, 400)
	pending := digestRequest(t, s, target, id, secret)
	restarted := NewServer(cfg, time.Hour, noFirewall(), StateStore{Path: cfg.StateFile}, nil)
	expectCode(t, restarted, pending, 401)
	s.trustedProxies = []string{"192.0.2.1/32"}
	spoof := tlsRequest("POST", target, "")
	spoof.Header.Set("X-Real-IP", "192.0.2.4")
	spoof.Header.Add("X-Forwarded-Proto", "https")
	spoof.Header.Add("X-Forwarded-Proto", "http")
	expectCode(t, s, spoof, 403)
	audit, err := os.ReadFile(cfg.StateFile + ".audit-v2.json")
	if err != nil || bytes.Contains(audit, []byte(secret)) || bytes.Contains(audit, []byte(r.Header.Get("Authorization"))) {
		t.Fatalf("audit contains credential or could not be loaded: %v", err)
	}
}

func TestCurlDigestSHA256(t *testing.T) {
	curl, err := exec.LookPath("curl")
	if err != nil {
		t.Skip("curl is unavailable")
	}
	s, _ := v2Fixture(t, noFirewall())
	id, secret := fixtureCredential(t, s)
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Skipf("localhost listener unavailable: %v", err)
	}
	authorization := make(chan string, 1)
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if header := r.Header.Get("Authorization"); header != "" {
			select {
			case authorization <- header:
			default:
			}
		}
		s.ServeHTTP(w, r)
	}))
	server.Listener = listener
	server.StartTLS()
	defer server.Close()
	cert := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw})
	certFile := filepath.Join(t.TempDir(), "ca.pem")
	if err := os.WriteFile(certFile, cert, 0600); err != nil {
		t.Fatal(err)
	}
	// Pass the isolated test credentials through stdin so process args contain none.
	config := `user = "` + id + ":" + secret + "\"" + "\n"
	command := exec.Command(curl, "-q", "--config", "-", "--digest", "--cacert", certFile, "--request", "POST",
		"--noproxy", "*", "--max-time", "5", "--silent", "--show-error", "--fail", server.URL+automationGrantPrefix+"tcp-443")
	command.Stdin = strings.NewReader(config)
	output, err := command.CombinedOutput()
	if err != nil || !bytes.Contains(output, []byte(`"port":443`)) {
		t.Fatalf("curl Digest failure: %v (%s)", err, output)
	}
	var header string
	select {
	case header = <-authorization:
	default:
		t.Fatal("curl did not send Digest authorization")
	}
	if !strings.HasPrefix(header, "Digest ") || !strings.Contains(header, "algorithm=SHA-256") {
		t.Fatal("curl did not negotiate SHA-256 Digest")
	}
	replay, err := http.NewRequest(http.MethodPost, server.URL+automationGrantPrefix+"tcp-443", nil)
	if err != nil {
		t.Fatal(err)
	}
	replay.Header.Set("Authorization", header)
	response, err := server.Client().Do(replay)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusUnauthorized {
		t.Fatalf("curl authorization replay: got %d, want 401", response.StatusCode)
	}
}

func TestSignedDeviceTamperReplayRestartAndRevocation(t *testing.T) {
	s, cfg := v2Fixture(t, noFirewall())
	private, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKIXPublicKey(&private.PublicKey)
	if err != nil {
		t.Fatal(err)
	}
	device, serverID, err := AddAdminDevice(cfg.StateFile, "Fixture device", base64.RawURLEncoding.EncodeToString(der))
	if err != nil {
		t.Fatal(err)
	}
	handler := s.signedAdmin(func(w http.ResponseWriter, r *http.Request, actor string) {
		if actor != "device:"+device.ID {
			t.Errorf("unexpected actor %s", actor)
		}
		w.WriteHeader(204)
	})
	sign := func(server, target, body string, timestamp time.Time) *http.Request {
		r := tlsRequest("POST", target, body)
		nonce, err := randomID(24)
		if err != nil {
			t.Fatal(err)
		}
		stamp := strconv.FormatInt(timestamp.Unix(), 10)
		payload := signingPayload(server, s.bootID, device.ID, r.Method, target, stamp, nonce, []byte(body))
		hash := sha256.Sum256(payload)
		sig, err := ecdsa.SignASN1(rand.Reader, private, hash[:])
		if err != nil {
			t.Fatal(err)
		}
		for key, value := range map[string]string{
			"Server": server, "Boot": s.bootID, "Device": device.ID, "Time": stamp, "Nonce": nonce, "Signature": base64.RawURLEncoding.EncodeToString(sig),
		} {
			r.Header.Set("X-PortKeeper-"+key, value)
		}
		return r
	}
	target := adminPrefix + "access"
	now := time.Now()
	r := sign(serverID, target, "", now)
	expectCode(t, handler, r, 204)
	expectCode(t, handler, r, 401)
	expectCode(t, handler, sign("another-server", target, "", now), 401)
	expectCode(t, handler, sign(serverID, target, "", now.Add(-2*time.Minute)), 401)
	tampered := sign(serverID, target, "", now)
	tampered.Method = "DELETE"
	expectCode(t, handler, tampered, 401)
	plain := sign(serverID, target, "", now)
	plain.TLS = nil
	expectCode(t, handler, plain, 403)
	crossBoot := sign(serverID, target, "", now)
	restarted := NewServer(cfg, time.Hour, noFirewall(), StateStore{Path: cfg.StateFile}, nil)
	expectCode(t, restarted.signedAdmin(func(http.ResponseWriter, *http.Request, string) { t.Error("replayed after restart") }), crossBoot, 401)
	if err := RevokeAdminDevice(cfg.StateFile, device.ID); err != nil {
		t.Fatal(err)
	}
	expectCode(t, handler, sign(serverID, target, "", now), 401)
	if err := RevokeAdminDevice(cfg.StateFile, device.ID); !errors.Is(err, errDeviceMissing) {
		t.Fatalf("second revoke: %v", err)
	}
}

func TestPermissionRevisionPersistsAcrossViews(t *testing.T) {
	s, cfg := v2Fixture(t, noFirewall())
	id, _ := fixtureCredential(t, s)
	path := "/ports/tcp-2222/clients"
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { s.portClientsHTTP(w, r, "tcp-2222") })
	expectCode(t, handler, tlsRequest("PUT", path, `{"revision":1,"clients":["`+id+`"]}`), 200)
	clientHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.automationAdminHTTP(w, r, []string{"clients", id})
	})
	expectCode(t, clientHandler, tlsRequest("PUT", "/clients/"+id, `{"revision":1,"name":"Fixture","ports":[]}`), 409)
	restarted := NewServer(cfg, time.Hour, noFirewall(), StateStore{Path: cfg.StateFile}, nil)
	registry, err := restarted.readAutomationLocked()
	if err != nil || registry.Revision != 2 || len(registry.Clients[id].Ports) != 2 {
		t.Fatalf("permissions failed to persist: %v", err)
	}
	expectCode(t, clientHandler, tlsRequest("PUT", "/clients/"+id, `{"revision":2,"name":"Fixture","ports":[]}`), 200)
	registry, err = restarted.readAutomationLocked()
	if err != nil || registry.Revision != 3 || len(registry.Clients[id].Ports) != 0 {
		t.Fatalf("permissions from second view failed to persist: %v", err)
	}
}

func TestManagedUpdateQueuesOnlyVerifiedStableRelease(t *testing.T) {
	root := t.TempDir()
	statusPath := filepath.Join(root, "status", "current.json")
	if err := os.Mkdir(filepath.Join(root, "requests"), 0750); err != nil {
		t.Fatal(err)
	}
	status := updateStatus{Phase: "available", Installed: "v1.0.0", Available: "v2.0.0"}
	if err := writePrivateJSON(statusPath, status); err != nil {
		t.Fatal(err)
	}
	action := func(name string) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { serveUpdate(w, r, name, root) })
	}
	expectCode(t, action("start"), tlsRequest("POST", "/update/start", `{"url":"https://example.test"}`), 400)
	var group sync.WaitGroup
	codes := make(chan int, 2)
	for i := 0; i < 2; i++ {
		group.Add(1)
		go func() {
			defer group.Done()
			codes <- dispatch(action("start"), tlsRequest("POST", "/update/start", "")).Code
		}()
	}
	group.Wait()
	a, b := <-codes, <-codes
	if a+b != 202+409 {
		t.Fatalf("concurrent queue statuses: %d and %d", a, b)
	}
	data, err := os.ReadFile(filepath.Join(root, "requests", "request"))
	if err != nil || string(data) != "start v2.0.0\n" {
		t.Fatalf("queued an unexpected request: %v", err)
	}
	w := expectCode(t, action("status"), tlsRequest("GET", "/update/status", ""), 200)
	if !bytes.Contains(w.Body.Bytes(), []byte(`"phase":"queued"`)) {
		t.Fatalf("incorrect update phase: %s", w.Body)
	}
	expectCode(t, action("history"), tlsRequest("GET", "/update/history", ""), 200)
}

func TestLegacyMigrationAndPermissionChanges(t *testing.T) {
	server, cfg := v2Fixture(t, noFirewall())
	controller := &adminController{service: server, configPath: filepath.Join(t.TempDir(), "config.yaml")}
	config := "access:\n  - port: 443\n    guid: fixture-alias-one\n" +
		"  - port: 443\n    guid: fixture-alias-two\n"
	if err := os.WriteFile(controller.configPath, []byte(config), 0600); err != nil {
		t.Fatal(err)
	}
	legacy, _, err := LoadConfig(controller.configPath)
	if err != nil || legacy.Access[0].PortID != legacy.Access[1].PortID {
		t.Fatalf("aliases did not migrate to the same port ID: %v", err)
	}
	cfg.Access[0].LegacyMode = "required"
	cfg.Access[0].LegacyClients = []string{"fixture-client"}
	cfg.Access[1].LegacyMode = "disabled"
	if err := server.ApplyConfig(cfg, time.Hour); err != nil {
		t.Fatal(err)
	}
	expectCode(t, server, tlsRequest("GET", "/fixture-alias-one", ""), 200)
	expectCode(t, server, tlsRequest("GET", "/fixture-alias-one?client_id=", ""), 200)
	expectCode(t, server, tlsRequest("GET", "/fixture-alias-one?client_id=unknown", ""), 200)
	expectCode(t, server, tlsRequest("GET", "/fixture-alias-one?client_id=fixture-client", ""), 200)
	expectCode(t, server, tlsRequest("GET", "/fixture-alias-two", ""), 404)
	cfg.Access[0].GUID = "fixture-rotated"
	if err := server.ApplyConfig(cfg, time.Hour); err != nil {
		t.Fatal(err)
	}
	expectCode(t, server, tlsRequest("GET", "/fixture-alias-one?client_id=fixture-client", ""), 404)
	if len(server.CurrentIPAccess(net.ParseIP("192.0.2.1"))) != 1 {
		t.Fatal("config change removed active legacy grant")
	}
	expectCode(t, server, tlsRequest("GET", "/fixture-rotated?client_id=fixture-client", ""), 200)
}

func TestBrowserV2RejectsDigestAndCrossOriginMutation(t *testing.T) {
	s, _ := v2Fixture(t, noFirewall())
	controller := &adminController{service: s}
	secret := bytes.Repeat([]byte{1}, 32)
	sessions := &adminSessions{entries: make(map[string]time.Time)}
	handler := controller.authorize("fixture", secret, sessions, controller.v2Browser("browser:fixture"))
	target := "/api/v2/browser/grants/443"
	digest := tlsRequest("GET", target, "")
	digest.Header.Set("Authorization", `Digest username="fixture"`)
	expectCode(t, handler, digest, 401)
	token, expires := createSession("fixture", secret)
	sessions.add(token, expires)
	form := tlsRequest("POST", target, `{"ip":"192.0.2.10"}`)
	form.AddCookie(&http.Cookie{Name: adminCookieName, Value: token})
	form.Header.Set("X-PortKeeper-Request", "1")
	form.Header.Set("Origin", "https://other.example")
	expectCode(t, handler, form, 403)
	form.Header.Set("Origin", "https://example.com")
	expectCode(t, handler, form, 200)
}

func TestCreatePortWithInitialAutomationClients(t *testing.T) {
	server, cfg := v2Fixture(t, noFirewall())
	id, _ := fixtureCredential(t, server)
	configPath := filepath.Join(t.TempDir(), "config.yaml")
	config := "state_file: " + cfg.StateFile + "\naccess:\n  - port: 443\n    guid: fixture-alias-one\n"
	if err := os.WriteFile(configPath, []byte(config), 0600); err != nil {
		t.Fatal(err)
	}
	controller := &adminController{service: server, configPath: configPath}
	validated, _, err := LoadConfig(configPath)
	if err != nil {
		t.Fatal(err)
	}
	change := portChange{
		Revision:       configRevision(validated),
		Rules:          []AccessRule{{Port: 8443}},
		ClientRevision: 1,
		InitialClients: []string{id},
	}
	target := "/api/v2/browser/ports"
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { controller.v2Admin(w, r, "browser:fixture") })
	body, err := json.Marshal(change)
	if err != nil {
		t.Fatal(err)
	}
	expectCode(t, handler, tlsRequest("POST", target, string(body)), 200)
	updated, _, err := LoadConfig(configPath)
	if err != nil {
		t.Fatal(err)
	}
	if len(updated.Access) != 2 || updated.Access[1].PortID == "" || updated.Access[1].GUID != "" || updated.Access[1].LegacyMode != "" {
		t.Fatalf("port was not created correctly: %+v", updated.Access)
	}
	registry, err := server.readAutomationLocked()
	if err != nil {
		t.Fatal(err)
	}
	client := registry.Clients[id]
	if registry.Revision != 2 || len(client.Ports) != 2 || client.Ports[1] != updated.Access[1].PortID {
		t.Fatalf("initial permission missing: %+v", client)
	}
	expectCode(t, handler, tlsRequest("POST", target, string(body)), 409)
}

func TestDigestExpiryRevocationAndUntrustedForwarding(t *testing.T) {
	s, _ := v2Fixture(t, noFirewall())
	id, secret := fixtureCredential(t, s)
	target := automationGrantPrefix + "tcp-443"
	expired := digestRequest(t, s, target, id, secret)
	parts, _ := parseDigest(expired.Header.Get("Authorization"))
	challenge := s.digestNonces[parts["nonce"]]
	challenge.Expires = time.Now().Add(-time.Second)
	s.digestNonces[parts["nonce"]] = challenge
	expectCode(t, s, expired, 401)
	plain := httptest.NewRequest("POST", target, nil)
	plain.Header.Set("X-Forwarded-Proto", "https")
	plain.Header.Set("X-Real-IP", "198.51.100.3")
	expectCode(t, s, plain, 403)
	valid := digestRequest(t, s, target, id, secret)
	valid.Header.Set("X-Real-IP", "198.51.100.3")
	w := expectCode(t, s, valid, 200)
	if !bytes.Contains(w.Body.Bytes(), []byte(`"ip":"192.0.2.1"`)) {
		t.Fatalf("untrusted proxy changed grant target: %s", w.Body)
	}
	waiting := digestRequest(t, s, target, id, secret)
	handle := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.automationAdminHTTP(w, r, []string{"clients", id})
	})
	expectCode(t, handle, tlsRequest("DELETE", "/clients/"+id, `{"revision":1}`), 200)
	expectCode(t, s, waiting, 401)
	if len(s.CurrentIPAccess(net.ParseIP("192.0.2.1"))) != 1 {
		t.Fatal("revoking a client shortened an existing temporary grant")
	}
}

func TestPortableConfigTransferPreservesExistingAliasesWithoutExportingCredentials(t *testing.T) {
	server, cfg := v2Fixture(t, noFirewall())
	configPath := filepath.Join(t.TempDir(), "config.yaml")
	config := "state_file: " + cfg.StateFile + "\naccess:\n  - port: 443\n    guid: fixture-alias-one\n"
	if err := os.WriteFile(configPath, []byte(config), 0600); err != nil {
		t.Fatal(err)
	}
	controller := &adminController{service: server, configPath: configPath}
	handler := http.HandlerFunc(controller.transferHTTP)
	target := "/api/v2/browser/transfer"
	export := expectCode(t, handler, tlsRequest("GET", target, ""), 200)
	if bytes.Contains(export.Body.Bytes(), []byte("fixture-alias-one")) {
		t.Fatal("portable export included a Legacy GUID")
	}
	var change configTransfer
	if err := json.Unmarshal(export.Body.Bytes(), &change); err != nil {
		t.Fatal(err)
	}
	change.Config.Access[0].GUID = "fixture-invalid-import"
	body, err := json.Marshal(change)
	if err != nil {
		t.Fatal(err)
	}
	expectCode(t, handler, tlsRequest("PUT", target, string(body)), 400)
	change.Config.Access[0].GUID = ""
	change.Config.Access[0].ServiceName = "Imported"
	body, err = json.Marshal(change)
	if err != nil {
		t.Fatal(err)
	}
	expectCode(t, handler, tlsRequest("PUT", target, string(body)), 200)
	expectCode(t, handler, tlsRequest("PUT", target, string(body)), 409)
	saved, _, err := LoadConfig(configPath)
	if err != nil || saved.Access[0].GUID != "fixture-alias-one" || saved.Access[0].ServiceName != "Imported" {
		t.Fatalf("portable import did not preserve the alias: %v", err)
	}
}
