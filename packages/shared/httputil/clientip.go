package httputil

import (
	"fmt"
	"net/http"
	"net/netip"

	chimiddleware "github.com/go-chi/chi/v5/middleware"
)

// ClientIP returns middleware that resolves the request's client IP and
// stores it in the request context, where chimiddleware.GetClientIP (and
// chimiddleware.Logger) read it. r.RemoteAddr is never modified.
//
// trustedProxyCIDRs lists the reverse proxies allowed to report a client IP
// via X-Forwarded-For:
//
//   - Empty: no proxy is trusted. The TCP peer (r.RemoteAddr) is the client
//     IP and every forwarding header is ignored. Behind a proxy this logs the
//     proxy's IP, which is safe but less useful; configure the CIDRs.
//   - Non-empty: X-Forwarded-For is honoured only when the TCP peer falls
//     inside one of the CIDRs. The chain is walked right to left, skipping
//     trusted hops; the first untrusted entry is the client. A peer outside
//     the CIDRs is itself the client and its headers are ignored.
//
// True-Client-IP and X-Real-IP are never read: they pass through from the
// client unless a proxy overwrites them, which is the spoofing hole in the
// deprecated chimiddleware.RealIP.
//
// Returns an error if any CIDR is invalid, so a bad config fails at startup
// instead of panicking inside chi.
func ClientIP(trustedProxyCIDRs []string) (func(http.Handler) http.Handler, error) {
	if len(trustedProxyCIDRs) == 0 {
		return chimiddleware.ClientIPFromRemoteAddr, nil
	}
	for _, cidr := range trustedProxyCIDRs {
		if _, err := netip.ParsePrefix(cidr); err != nil {
			return nil, fmt.Errorf("invalid trusted proxy CIDR %q (want e.g. 10.0.0.0/8 or 127.0.0.1/32): %w", cidr, err)
		}
	}
	return chimiddleware.ClientIPFromXFF(trustedProxyCIDRs...), nil
}
