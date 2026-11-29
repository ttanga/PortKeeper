package portkeeper

import (
	"crypto/tls"
	"errors"
	"net"
	"net/http"
	"net/url"
	"slices"
)

func trustedProxy(peer net.IP, networks []string) bool {
	for _, cidr := range networks {
		_, network, err := net.ParseCIDR(cidr)
		if err == nil && network.Contains(peer) {
			return true
		}
	}
	return false
}

// Forwarded transport is accepted only from a configured peer and only when it
// supplies an unambiguous source and an exact, single protocol header.
func requestHTTPS(r *http.Request, trusted []string) bool {
	peer, err := remoteIP(r.RemoteAddr)
	if err != nil || !trustedProxy(peer, trusted) {
		return r.TLS != nil
	}
	if _, err := requestIP(r, trusted); err != nil {
		return false
	}
	values := r.Header.Values("X-Forwarded-Proto")
	if len(values) != 1 || (values[0] != "http" && values[0] != "https") {
		return false
	}
	return values[0] == "https"
}

var verifiedProxyTLS = &tls.ConnectionState{}

func (s *Server) secureBrowserRequest(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		secure := requestHTTPS(r, s.trustedProxies)
		s.mu.Unlock()
		// Keep the actual TLS state for direct sessions. Supply a marker for
		// validated reverse proxies and clear it for their plaintext clients.
		if secure && r.TLS == nil {
			copy := r.Clone(r.Context())
			copy.TLS = verifiedProxyTLS
			r = copy
		} else if !secure && r.TLS != nil {
			copy := r.Clone(r.Context())
			copy.TLS = nil
			r = copy
		}
		next.ServeHTTP(w, r)
	})
}

func parseBoundedQuery(r *http.Request, allowed ...string) (url.Values, error) {
	params, err := url.ParseQuery(r.URL.RawQuery)
	if len(r.URL.RawQuery) > 1024 || err != nil {
		return nil, errors.New("invalid query")
	}
	for name, values := range params {
		if !slices.Contains(allowed, name) || len(values) != 1 || !safeIDValue(values[0], 128) {
			return nil, errors.New("invalid query")
		}
	}
	return params, nil
}
