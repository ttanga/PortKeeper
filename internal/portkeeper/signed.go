package portkeeper

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode"
)

const adminPrefix = "/api/v2/admin/"
const signingTolerance = time.Minute
const adminNonceLimit = 8192

func signingPayload(serverID, boot, device, method, target, timestamp, nonce string, body []byte) []byte {
	return []byte(strings.Join([]string{"PK-SIGN-2", serverID, boot, device, method, target, sha256Hex(string(body)), timestamp, nonce}, "\n"))
}

func (s *Server) signedAdmin(next func(http.ResponseWriter, *http.Request, string)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.TLS == nil || s.bootID == "" {
			v2Error(w, http.StatusForbidden, "https_required")
			return
		}
		if r.URL.Path == adminPrefix+"challenge" && r.Method == http.MethodGet && r.RequestURI == r.URL.Path {
			registry, err := readDevices(s.store.Path)
			if err != nil {
				v2Error(w, http.StatusNotFound, "enrollment_required")
				return
			}
			writeAdminJSON(w, http.StatusOK, map[string]any{
				"server_id": registry.ServerID, "boot_id": s.bootID, "server_time": time.Now().UTC(),
			})
			return
		}
		if r.RequestURI != r.URL.RequestURI() || len(r.RequestURI) > 2048 || strings.ContainsAny(r.RequestURI, "\r\n") {
			v2Error(w, http.StatusBadRequest, "invalid_target")
			return
		}
		body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 1<<20))
		if err != nil {
			v2Error(w, http.StatusBadRequest, "invalid_body")
			return
		}
		r.Body = io.NopCloser(bytes.NewReader(body))

		deviceID, err := s.verifyAdmin(r, body, time.Now())
		if err != nil {
			v2Error(w, http.StatusUnauthorized, "invalid_device_signature")
			return
		}
		next(w, r, "device:"+deviceID)
	}
}

func (s *Server) verifyAdmin(r *http.Request, body []byte, now time.Time) (string, error) {
	fail := errors.New("invalid request signature")
	headers := make(map[string]string)
	for _, name := range []string{"Server", "Boot", "Device", "Time", "Nonce", "Signature"} {
		values := r.Header.Values("X-PortKeeper-" + name)
		if len(values) != 1 || !safeIDValue(values[0], 128) {
			return "", fail
		}
		headers[name] = values[0]
	}
	timestamp, err := strconv.ParseInt(headers["Time"], 10, 64)
	if err != nil || strconv.FormatInt(timestamp, 10) != headers["Time"] ||
		timestamp < now.Add(-signingTolerance).Unix() || timestamp > now.Add(signingTolerance).Unix() ||
		headers["Boot"] != s.bootID || !safeID.MatchString(headers["Device"]) {
		return "", fail
	}
	nonce := headers["Nonce"]
	decoded, err := base64.RawURLEncoding.DecodeString(nonce)
	if err != nil || len(decoded) != 24 || base64.RawURLEncoding.EncodeToString(decoded) != nonce {
		return "", fail
	}
	sig, err := base64.RawURLEncoding.DecodeString(headers["Signature"])
	if err != nil || len(sig) > 72 {
		return "", fail
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	registry, err := readDevices(s.store.Path)
	if err != nil || registry.ServerID != headers["Server"] {
		return "", fail
	}
	device, exists := registry.Devices[headers["Device"]]
	if !exists || device.Revoked {
		return "", fail
	}
	key, err := parseDeviceKey(device.PublicKey)
	if err != nil {
		return "", fail
	}
	for id, expiry := range s.adminNonces {
		if !expiry.After(now) {
			delete(s.adminNonces, id)
		}
	}
	nonceKey := device.ID + ":" + nonce
	if _, replay := s.adminNonces[nonceKey]; replay || len(s.adminNonces) >= adminNonceLimit {
		return "", fail
	}
	payload := signingPayload(registry.ServerID, s.bootID, device.ID, r.Method, r.RequestURI, headers["Time"], nonce, body)
	hash := sha256.Sum256(payload)
	if !ecdsa.VerifyASN1(key, hash[:], sig) {
		return "", fail
	}
	s.adminNonces[nonceKey] = time.Unix(timestamp, 0).Add(signingTolerance + time.Second)
	return device.ID, nil
}

func safeIDValue(value string, max int) bool {
	return len(value) > 0 && len(value) <= max && !strings.ContainsAny(value, " ,") && !strings.ContainsFunc(value, unicode.IsControl)
}
