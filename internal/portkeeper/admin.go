package portkeeper

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	webadmin "github.com/ttanga/PortKeeper/web/admin"
)

const (
	adminCredentialsPath = "/var/lib/portkeeper/admin.json"
	adminCookieName      = "portkeeper_admin"
	passwordIterations   = 310000
	sessionLifetime      = 12 * time.Hour
)

type adminCredentials struct {
	Username      string `json:"username"`
	Salt          string `json:"salt"`
	PasswordHash  string `json:"password_hash"`
	SessionSecret string `json:"session_secret"`
}

type adminController struct {
	configPath string
	service    *Server
	mu         sync.Mutex
}

type adminSessions struct {
	mu      sync.Mutex
	entries map[string]time.Time
}

func (s *adminSessions) add(token string, expires time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := time.Now()
	for key, expiry := range s.entries {
		if !expiry.After(now) {
			delete(s.entries, key)
		}
	}
	s.entries[token] = expires
}

func (s *adminSessions) valid(token string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	expires, ok := s.entries[token]
	if !ok {
		return false
	}
	if !expires.After(time.Now()) {
		delete(s.entries, token)
		return false
	}
	return true
}

func (s *adminSessions) revoke(token string) {
	s.mu.Lock()
	delete(s.entries, token)
	s.mu.Unlock()
}

func CreateAdminCredentials(username, password string) error {
	username = strings.TrimSpace(username)
	if username == "" {
		return errors.New("admin username is required")
	}
	salt := make([]byte, 16)
	secret := make([]byte, 32)
	if _, err := rand.Read(salt); err != nil {
		return fmt.Errorf("generate password salt: %w", err)
	}
	if _, err := rand.Read(secret); err != nil {
		return fmt.Errorf("generate session secret: %w", err)
	}
	creds := adminCredentials{
		Username:      username,
		Salt:          hex.EncodeToString(salt),
		PasswordHash:  hex.EncodeToString(derivePassword([]byte(password), salt, passwordIterations)),
		SessionSecret: base64.RawURLEncoding.EncodeToString(secret),
	}
	data, err := json.MarshalIndent(creds, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(adminCredentialsPath), 0750); err != nil {
		return err
	}
	group, err := user.LookupGroup("portkeeper")
	if err != nil {
		return fmt.Errorf("lookup portkeeper group: %w", err)
	}
	gid, err := strconv.Atoi(group.Gid)
	if err != nil {
		return fmt.Errorf("parse portkeeper group id: %w", err)
	}
	tmp, err := os.CreateTemp(filepath.Dir(adminCredentialsPath), ".admin-credentials-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	defer tmp.Close()
	if _, err := tmp.Write(data); err != nil {
		return err
	}
	if err := tmp.Chown(0, gid); err != nil {
		return fmt.Errorf("set admin credentials ownership: %w", err)
	}
	if err := tmp.Chmod(0640); err != nil {
		return err
	}
	if err := tmp.Sync(); err != nil {
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), adminCredentialsPath)
}

func derivePassword(password, salt []byte, iterations int) []byte {
	var block [4]byte
	block[3] = 1
	mac := hmac.New(sha256.New, password)
	_, _ = mac.Write(salt)
	_, _ = mac.Write(block[:])
	u := mac.Sum(nil)
	out := append([]byte(nil), u...)
	for i := 1; i < iterations; i++ {
		mac.Reset()
		_, _ = mac.Write(u)
		u = mac.Sum(nil)
		for j := range out {
			out[j] ^= u[j]
		}
	}
	return out
}

func NewAdminHandler(configPath string, service *Server) (http.Handler, error) {
	return newAdminHandler(configPath, service, adminCredentialsPath)
}

func newAdminHandler(configPath string, service *Server, credentialsPath string) (http.Handler, error) {
	data, err := os.ReadFile(credentialsPath)
	if os.IsNotExist(err) {
		log.Print("Browser administration unavailable: administrator credentials are missing; create an administrator with -admin-create and restart PortKeeper. Device API remains enabled.")
		controller := &adminController{configPath: configPath, service: service}
		mux := http.NewServeMux()
		mux.Handle(adminPrefix, service.signedAdmin(controller.v2Admin))
		return service.secureBrowserRequest(securityHeaders(mux)), nil
	}
	if err != nil {
		return nil, fmt.Errorf("read admin credentials (%s): %w; create an administrator with -admin-create", credentialsPath, err)
	}
	var creds adminCredentials
	if err := json.Unmarshal(data, &creds); err != nil {
		return nil, fmt.Errorf("parse admin credentials: %w", err)
	}
	if creds.Username == "" || creds.Salt == "" || creds.PasswordHash == "" || creds.SessionSecret == "" {
		return nil, errors.New("admin credentials file is incomplete")
	}
	salt, err := hex.DecodeString(creds.Salt)
	if err != nil {
		return nil, errors.New("invalid admin password salt")
	}
	hash, err := hex.DecodeString(creds.PasswordHash)
	if err != nil {
		return nil, errors.New("invalid admin password hash")
	}
	secret, err := base64.RawURLEncoding.DecodeString(creds.SessionSecret)
	if err != nil || len(secret) < 32 {
		return nil, errors.New("invalid admin session secret")
	}

	controller := &adminController{configPath: configPath, service: service}
	sessions := &adminSessions{entries: make(map[string]time.Time)}
	var passwordMu sync.Mutex
	loginLimiter := NewRateLimiter(5, time.Minute)
	passwordLimiter := NewRateLimiter(5, time.Minute)
	failures := newLoginFailures()
	mux := http.NewServeMux()
	mux.HandleFunc("/api/login", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || !validBrowserMutation(r) {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		ip, err := service.clientIP(r)
		if err != nil {
			http.Error(w, "invalid remote address", http.StatusBadRequest)
			return
		}
		if retry := failures.remaining(ip.String(), time.Now()); retry > 0 {
			w.Header().Set("Retry-After", strconv.Itoa(retryAfterSeconds(retry)))
			http.Error(w, "login temporarily blocked", http.StatusTooManyRequests)
			return
		}
		{
			if allowed, retry := loginLimiter.Allow(ip.String(), time.Now()); !allowed {
				w.Header().Set("Retry-After", strconv.Itoa(retryAfterSeconds(retry)))
				http.Error(w, "too many login attempts", http.StatusTooManyRequests)
				return
			}
		}
		r.Body = http.MaxBytesReader(w, r.Body, 16<<10)
		var input struct {
			Username string `json:"username"`
			Password string `json:"password"`
		}
		if err := json.NewDecoder(r.Body).Decode(&input); err != nil {
			http.Error(w, "invalid request", http.StatusBadRequest)
			return
		}
		passwordMu.Lock()
		defer passwordMu.Unlock()
		candidate := derivePassword([]byte(input.Password), salt, passwordIterations)
		if subtle.ConstantTimeCompare(candidate, hash) != 1 || subtle.ConstantTimeCompare([]byte(input.Username), []byte(creds.Username)) != 1 {
			failures.record(ip.String(), time.Now())
			http.Error(w, "invalid username or password", http.StatusUnauthorized)
			return
		}
		if retry := failures.success(ip.String(), time.Now()); retry > 0 {
			w.Header().Set("Retry-After", strconv.Itoa(retryAfterSeconds(retry)))
			http.Error(w, "login temporarily blocked", http.StatusTooManyRequests)
			return
		}
		token, expires := createSession(creds.Username, secret)
		sessions.add(token, expires)
		http.SetCookie(w, &http.Cookie{Name: adminCookieName, Value: token, Path: "/", HttpOnly: true, Secure: r.TLS != nil, SameSite: http.SameSiteStrictMode, Expires: expires, MaxAge: int(sessionLifetime.Seconds())})
		writeAdminJSON(w, http.StatusOK, map[string]bool{"authenticated": true})
	})
	mux.HandleFunc("/api/password", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.TLS == nil || !validBrowserMutation(r) {
			http.Error(w, "secure browser request required", http.StatusForbidden)
			return
		}
		passwordMu.Lock()
		defer passwordMu.Unlock()
		if !authenticated(r, creds.Username, secret, sessions) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		ip, err := service.clientIP(r)
		if err != nil {
			http.Error(w, "invalid remote address", http.StatusBadRequest)
			return
		}
		if allowed, retry := passwordLimiter.Allow(ip.String(), time.Now()); !allowed {
			w.Header().Set("Retry-After", strconv.Itoa(retryAfterSeconds(retry)))
			http.Error(w, "too many password change attempts", http.StatusTooManyRequests)
			return
		}
		r.Body = http.MaxBytesReader(w, r.Body, 16<<10)
		var input struct {
			Current string `json:"current_password"`
			New string `json:"new_password"`
		}
		if err := json.NewDecoder(r.Body).Decode(&input); err != nil || len(input.New) < 12 || len(input.New) > 1024 {
			http.Error(w, "new password must be 12 to 1024 bytes", http.StatusBadRequest)
			return
		}
		if subtle.ConstantTimeCompare(derivePassword([]byte(input.Current), salt, passwordIterations), hash) != 1 {
			http.Error(w, "incorrect current password", http.StatusForbidden)
			return
		}
		newSalt := make([]byte, 16)
		if _, err := rand.Read(newSalt); err != nil {
			http.Error(w, "password change failed", http.StatusInternalServerError)
			return
		}
		newHash := derivePassword([]byte(input.New), newSalt, passwordIterations)
		next := adminCredentials{Username: creds.Username, Salt: hex.EncodeToString(newSalt), PasswordHash: hex.EncodeToString(newHash), SessionSecret: creds.SessionSecret}
		data, err := json.MarshalIndent(next, "", "  ")
		if err != nil || atomicWrite(credentialsPath, data, 0600) != nil {
			http.Error(w, "password change failed", http.StatusInternalServerError)
			return
		}
		salt, hash = newSalt, newHash
		sessions.mu.Lock()
		clear(sessions.entries)
		sessions.mu.Unlock()
		http.SetCookie(w, &http.Cookie{Name: adminCookieName, Value: "", Path: "/", HttpOnly: true, Secure: true, SameSite: http.SameSiteStrictMode, MaxAge: -1, Expires: time.Unix(1, 0)})
		writeAdminJSON(w, http.StatusOK, map[string]bool{"changed": true})
	})
	mux.HandleFunc("/api/session", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		if !authenticated(r, creds.Username, secret, sessions) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		writeAdminJSON(w, http.StatusOK, map[string]bool{"authenticated": true})
	})
	mux.HandleFunc("/api/logout", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || !validBrowserMutation(r) {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		if cookie, err := r.Cookie(adminCookieName); err == nil {
			sessions.revoke(cookie.Value)
		}
		http.SetCookie(w, &http.Cookie{Name: adminCookieName, Value: "", Path: "/", HttpOnly: true, Secure: r.TLS != nil, SameSite: http.SameSiteStrictMode, MaxAge: -1, Expires: time.Unix(1, 0)})
		writeAdminJSON(w, http.StatusOK, map[string]bool{"authenticated": false})
	})
	mux.Handle("/api/config", controller.authorize(creds.Username, secret, sessions, http.HandlerFunc(controller.configHandler)))
	mux.Handle("/api/firewall/apply", controller.authorize(creds.Username, secret, sessions, http.HandlerFunc(controller.applyFirewallHandler)))
	mux.Handle("/api/access/current-ip", controller.authorize(creds.Username, secret, sessions, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		controller.grantCurrentIPHandler(w, r, "browser:"+creds.Username)
	})))
	mux.Handle("/api/access/current-ip/status", controller.authorize(creds.Username, secret, sessions, http.HandlerFunc(controller.currentIPStatusHandler)))

	mux.Handle("/api/v2/browser/", controller.authorize(creds.Username, secret, sessions, controller.v2Browser("browser:"+creds.Username)))
	mux.Handle(adminPrefix, service.signedAdmin(controller.v2Admin))

	staticFS, err := webadmin.SubFS()
	if err != nil {
		return nil, err
	}
	static := http.FileServer(http.FS(staticFS))
	mux.Handle("/", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/api/") {
			http.NotFound(w, r)
			return
		}
		if r.URL.Path != "/" {
			if f, err := staticFS.Open(strings.TrimPrefix(filepath.Clean(r.URL.Path), "/")); err == nil {
				_ = f.Close()
				static.ServeHTTP(w, r)
				return
			}
		}
		http.ServeFileFS(w, r, staticFS, "index.html")
	}))
	return service.secureBrowserRequest(securityHeaders(mux)), nil
}

func (c *adminController) authorize(username string, secret []byte, sessions *adminSessions, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !authenticated(r, username, secret, sessions) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		next.ServeHTTP(w, r)
	})
}

func (c *adminController) configHandler(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		cfg, _, err := LoadConfig(c.configPath)
		if err != nil {
			http.Error(w, "failed to read configuration", http.StatusInternalServerError)
			return
		}
		w.Header().Set("ETag", strconv.Quote(configRevision(cfg)))
		writeAdminJSON(w, http.StatusOK, cfg)
	case http.MethodPut:
		if !validBrowserMutation(r) {
			http.Error(w, "invalid request origin", http.StatusForbidden)
			return
		}
		r.Body = http.MaxBytesReader(w, r.Body, 1<<20)
		var next Config
		if err := json.NewDecoder(r.Body).Decode(&next); err != nil {
			http.Error(w, "invalid configuration", http.StatusBadRequest)
			return
		}
		c.mu.Lock()
		defer c.mu.Unlock()
		current, _, err := LoadConfig(c.configPath)
		if err != nil {
			http.Error(w, "failed to read current configuration", http.StatusInternalServerError)
			return
		}
		if match := r.Header.Get("If-Match"); match != "" && match != strconv.Quote(configRevision(current)) {
			http.Error(w, "configuration changed; reload before saving", http.StatusPreconditionFailed)
			return
		}
		// Port permissions follow the TCP port across edits to its legacy aliases.
		// A newly created port gets a fresh identity even if its number was used before.
		byPort := make(map[uint16]string)
		for _, rule := range current.Access {
			byPort[rule.Port] = rule.PortID
		}
		for i := range next.Access {
			rule := &next.Access[i]
			id := byPort[rule.Port]
			if id == "" {
				id, err = randomID(18)
				if err != nil {
					http.Error(w, "failed to allocate port ID", http.StatusInternalServerError)
					return
				}
				byPort[rule.Port] = id
			}
			rule.PortID = id
		}
		// Listener, state storage and admin transport are host-level settings.
		next.ListenAddr = current.ListenAddr
		if next.TrustedProxies == nil {
			next.TrustedProxies = current.TrustedProxies
		}
		next.StateFile = current.StateFile
		next.Admin.Enabled = current.Admin.Enabled
		next.Admin.ListenAddr = current.Admin.ListenAddr
		next, ttl, err := ValidateConfig(next)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if next.Admin.HTTPS && (next.Admin.TLSCertFile != current.Admin.TLSCertFile || next.Admin.TLSKeyFile != current.Admin.TLSKeyFile || !current.Admin.HTTPS) {
			if _, err := tls.LoadX509KeyPair(next.Admin.TLSCertFile, next.Admin.TLSKeyFile); err != nil {
				http.Error(w, "TLS certificate/key cannot be loaded by PortKeeper", http.StatusBadRequest)
				return
			}
		}
		restartRequired := next.Admin.HTTPS != current.Admin.HTTPS
		if err := c.persistConfig(next, ttl, next.Version == 2); err != nil {
			http.Error(w, "configuration save or apply failed", http.StatusInternalServerError)
			return
		}
		w.Header().Set("ETag", strconv.Quote(configRevision(next)))
		writeAdminJSON(w, http.StatusOK, map[string]any{"saved": true, "restart_required": restartRequired, "config": next})
	default:
		w.Header().Set("Allow", "GET, PUT")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

func (c *adminController) backupConfig(data []byte) error {
	cfg, _, err := LoadConfig(c.configPath)
	if err != nil {
		return err
	}
	dir := filepath.Join(filepath.Dir(cfg.StateFile), "config-backups")
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	name := "config-" + time.Now().UTC().Format("20060102T150405.000000000Z") + ".yaml"
	return os.WriteFile(filepath.Join(dir, name), data, 0600)
}

func (c *adminController) applyFirewallHandler(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost || !validBrowserMutation(r) {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	cfg, ttl, err := LoadConfig(c.configPath)
	if err != nil {
		http.Error(w, "failed to read configuration", http.StatusInternalServerError)
		return
	}
	ports := make([]uint16, 0, len(cfg.Access))
	for _, rule := range cfg.Access {
		ports = append(ports, rule.Port)
	}
	if err := c.service.ApplyConfig(cfg, ttl); err != nil {
		http.Error(w, "failed to apply firewall rules: "+err.Error(), http.StatusInternalServerError)
		return
	}
	writeAdminJSON(w, http.StatusOK, map[string]any{"applied": true, "ports": ports, "mode": "temporary-ip-allowlist"})
}

func (c *adminController) grantCurrentIPHandler(w http.ResponseWriter, r *http.Request, actor string) {
	if r.Method != http.MethodPost || !validBrowserMutation(r) {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 4<<10)
	var input struct {
		Port uint16 `json:"port"`
	}
	if err := json.NewDecoder(r.Body).Decode(&input); err != nil || input.Port == 0 {
		http.Error(w, "invalid port", http.StatusBadRequest)
		return
	}
	s := c.service
	s.mu.Lock()
	defer s.mu.Unlock()
	ip, err := requestIP(r, s.trustedProxies)
	if err != nil {
		http.Error(w, "unable to determine client IP", http.StatusBadRequest)
		return
	}
	event := AuditEvent{Method: "admin_current_ip", Actor: actor, Verified: true, Port: input.Port,
		SourceIP: ip.String(), TargetIP: ip.String(), Result: "denied"}
	defer func() { s.auditLocked(event) }()
	entry, err := s.grantLocked(input.Port, ip, s.ttl, "", false)
	if err != nil {
		if errors.Is(err, errGrantPort) {
			event.Reason = "port_not_found"
			http.Error(w, "port is not configured", http.StatusBadRequest)
			return
		}
		event.Reason = "grant_operation_failed"
		http.Error(w, "failed to grant access", http.StatusInternalServerError)
		return
	}
	event.Result = "ok"
	event.ExpiresAt = &entry.ExpiresAt
	writeAdminJSON(w, http.StatusOK, map[string]any{
		"granted": true, "ip": ip.String(), "port": input.Port,
		"expires_at": entry.ExpiresAt.UTC().Format(time.RFC3339),
		"expires_in": int64(time.Until(entry.ExpiresAt).Seconds()),
	})
}

func (c *adminController) currentIPStatusHandler(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", http.MethodGet)
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	// Resolve the client using the configured trusted proxy policy.
	ip, err := c.service.clientIP(r)
	if err != nil {
		http.Error(w, "unable to determine client IP", http.StatusBadRequest)
		return
	}
	entries := c.service.CurrentIPAccess(ip)
	writeAdminJSON(w, http.StatusOK, map[string]any{
		"ip": ip.String(), "entries": entries,
	})
}

func validBrowserMutation(r *http.Request) bool {
	values := r.Header.Values("X-PortKeeper-Request")
	if len(values) != 1 || values[0] != "1" {
		return false
	}
	origins := r.Header.Values("Origin")
	if len(origins) != 1 {
		return false
	}
	parsed, err := url.Parse(origins[0])
	if err != nil || parsed.Host == "" || parsed.User != nil || parsed.Path != "" || parsed.RawQuery != "" || parsed.Fragment != "" || !strings.EqualFold(parsed.Host, r.Host) {
		return false
	}
	if r.TLS != nil && parsed.Scheme != "https" {
		return false
	}
	if r.TLS == nil && parsed.Scheme != "http" {
		return false
	}
	return true
}

func createSession(username string, secret []byte) (string, time.Time) {
	expires := time.Now().Add(sessionLifetime).UTC()
	nonce := make([]byte, 16)
	_, _ = rand.Read(nonce)
	payload := username + "|" + strconv.FormatInt(expires.Unix(), 10) + "|" + base64.RawURLEncoding.EncodeToString(nonce)
	mac := hmac.New(sha256.New, secret)
	_, _ = mac.Write([]byte(payload))
	token := base64.RawURLEncoding.EncodeToString([]byte(payload)) + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	return token, expires
}

func authenticated(r *http.Request, username string, secret []byte, sessions *adminSessions) bool {
	cookie, err := r.Cookie(adminCookieName)
	if err != nil {
		return false
	}
	parts := strings.Split(cookie.Value, ".")
	if len(parts) != 2 {
		return false
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return false
	}
	signature, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return false
	}
	mac := hmac.New(sha256.New, secret)
	_, _ = mac.Write(payload)
	if !hmac.Equal(signature, mac.Sum(nil)) {
		return false
	}
	fields := strings.Split(string(payload), "|")
	if len(fields) != 3 || fields[0] != username {
		return false
	}
	expires, err := strconv.ParseInt(fields[1], 10, 64)
	return err == nil && time.Now().Unix() < expires && sessions.valid(cookie.Value)
}

func securityHeaders(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("X-Frame-Options", "DENY")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Content-Security-Policy", "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'")
		if r.TLS != nil {
			w.Header().Set("Strict-Transport-Security", "max-age=31536000")
		}
		if strings.HasPrefix(r.URL.Path, "/api/") {
			w.Header().Set("Cache-Control", "no-store")
		}
		next.ServeHTTP(w, r)
	})
}

func writeAdminJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}
