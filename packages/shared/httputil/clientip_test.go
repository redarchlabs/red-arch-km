package httputil

import (
	"bytes"
	"log"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	chimiddleware "github.com/go-chi/chi/v5/middleware"
)

// spoofHeaders are the headers the deprecated chimiddleware.RealIP trusted
// unconditionally. An untrusted peer sets all of them to a forged address.
var spoofHeaders = map[string]string{
	"True-Client-IP":  "6.6.6.6",
	"X-Real-IP":       "6.6.6.6",
	"X-Forwarded-For": "6.6.6.6",
}

// resolve runs a request through ClientIP and reports what GetClientIP saw
// and what r.RemoteAddr was by the time the handler ran.
func resolve(t *testing.T, trusted []string, remoteAddr string, headers map[string]string) (clientIP, seenRemoteAddr string) {
	t.Helper()
	mw, err := ClientIP(trusted)
	if err != nil {
		t.Fatalf("ClientIP(%v): %v", trusted, err)
	}
	h := mw(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		clientIP = chimiddleware.GetClientIP(r.Context())
		seenRemoteAddr = r.RemoteAddr
	}))
	req := httptest.NewRequest(http.MethodGet, "/", nil)
	req.RemoteAddr = remoteAddr
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	h.ServeHTTP(httptest.NewRecorder(), req)
	return clientIP, seenRemoteAddr
}

func TestClientIP(t *testing.T) {
	proxies := []string{"10.0.0.0/8", "fd00::/8"}

	tests := []struct {
		name       string
		trusted    []string
		remoteAddr string
		headers    map[string]string
		want       string
	}{
		{
			name:       "no proxies configured: spoofed headers ignored",
			remoteAddr: "203.0.113.7:51234",
			headers:    spoofHeaders,
			want:       "203.0.113.7",
		},
		{
			name:       "no proxies configured: no headers",
			remoteAddr: "203.0.113.7:51234",
			want:       "203.0.113.7",
		},
		{
			name:       "untrusted peer: spoofed headers ignored",
			trusted:    proxies,
			remoteAddr: "203.0.113.7:51234",
			headers:    spoofHeaders,
			want:       "203.0.113.7",
		},
		{
			name:       "untrusted peer: forged XFF naming a trusted proxy ignored",
			trusted:    proxies,
			remoteAddr: "203.0.113.7:51234",
			headers:    map[string]string{"X-Forwarded-For": "6.6.6.6, 10.0.0.5"},
			want:       "203.0.113.7",
		},
		{
			name:       "untrusted IPv6 peer: spoofed headers ignored",
			trusted:    proxies,
			remoteAddr: "[2001:db8::1]:51234",
			headers:    spoofHeaders,
			want:       "2001:db8::1",
		},
		{
			name:       "trusted proxy: client taken from XFF",
			trusted:    proxies,
			remoteAddr: "10.0.0.5:443",
			headers:    map[string]string{"X-Forwarded-For": "198.51.100.20"},
			want:       "198.51.100.20",
		},
		{
			name:       "trusted proxy: client-prepended XFF entry ignored",
			trusted:    proxies,
			remoteAddr: "10.0.0.5:443",
			headers:    map[string]string{"X-Forwarded-For": "6.6.6.6, 198.51.100.20"},
			want:       "198.51.100.20",
		},
		{
			name:       "trusted proxy chain: trusted hops skipped",
			trusted:    proxies,
			remoteAddr: "10.0.0.5:443",
			headers:    map[string]string{"X-Forwarded-For": "6.6.6.6, 198.51.100.20, 10.1.2.3"},
			want:       "198.51.100.20",
		},
		{
			name:       "trusted proxy: True-Client-IP and X-Real-IP never read",
			trusted:    proxies,
			remoteAddr: "10.0.0.5:443",
			headers: map[string]string{
				"True-Client-IP":  "6.6.6.6",
				"X-Real-IP":       "6.6.6.6",
				"X-Forwarded-For": "198.51.100.20",
			},
			want: "198.51.100.20",
		},
		{
			name:       "trusted proxy: v4-mapped XFF entry folds to IPv4",
			trusted:    proxies,
			remoteAddr: "10.0.0.5:443",
			headers:    map[string]string{"X-Forwarded-For": "6.6.6.6, ::ffff:198.51.100.20"},
			want:       "198.51.100.20",
		},
		{
			name:       "trusted v4-mapped peer: treated as its IPv4 address",
			trusted:    proxies,
			remoteAddr: "[::ffff:10.0.0.5]:443",
			headers:    map[string]string{"X-Forwarded-For": "198.51.100.20"},
			want:       "198.51.100.20",
		},
		{
			name:       "trusted proxy, no XFF: no client IP (fail closed)",
			trusted:    proxies,
			remoteAddr: "10.0.0.5:443",
			headers:    map[string]string{"X-Real-IP": "6.6.6.6"},
			want:       "",
		},
		{
			name:       "trusted proxy: garbage XFF entry fails closed",
			trusted:    proxies,
			remoteAddr: "10.0.0.5:443",
			headers:    map[string]string{"X-Forwarded-For": "6.6.6.6, not-an-ip"},
			want:       "",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, seen := resolve(t, tt.trusted, tt.remoteAddr, tt.headers)
			if got != tt.want {
				t.Errorf("GetClientIP = %q, want %q", got, tt.want)
			}
			if seen != tt.remoteAddr {
				t.Errorf("RemoteAddr mutated: got %q, want %q", seen, tt.remoteAddr)
			}
		})
	}
}

// TestClientIP_MultipleXFFHeaders checks that repeated X-Forwarded-For lines
// are merged in order, so a client cannot pick which line is read by sending
// its own header ahead of the proxy's.
func TestClientIP_MultipleXFFHeaders(t *testing.T) {
	mw, err := ClientIP([]string{"10.0.0.0/8"})
	if err != nil {
		t.Fatal(err)
	}
	var got string
	h := mw(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got = chimiddleware.GetClientIP(r.Context())
	}))
	req := httptest.NewRequest(http.MethodGet, "/", nil)
	req.RemoteAddr = "10.0.0.5:443"
	req.Header.Add("X-Forwarded-For", "6.6.6.6")
	req.Header.Add("X-Forwarded-For", "198.51.100.20, 10.1.2.3")
	h.ServeHTTP(httptest.NewRecorder(), req)
	if got != "198.51.100.20" {
		t.Errorf("GetClientIP = %q, want %q", got, "198.51.100.20")
	}
}

func TestClientIP_InvalidCIDR(t *testing.T) {
	for _, bad := range []string{"10.0.0.1", "10.0.0.0/33", "not-a-cidr", ""} {
		t.Run(bad, func(t *testing.T) {
			mw, err := ClientIP([]string{"10.0.0.0/8", bad})
			if err == nil {
				t.Fatalf("ClientIP accepted invalid CIDR %q", bad)
			}
			if mw != nil {
				t.Error("ClientIP returned middleware alongside an error")
			}
			if !strings.Contains(err.Error(), "invalid trusted proxy CIDR") {
				t.Errorf("error %q does not name the problem", err)
			}
		})
	}
}

// TestClientIP_RequestLogger checks the access log records the resolved
// client IP, not a value forged in a request header.
func TestClientIP_RequestLogger(t *testing.T) {
	tests := []struct {
		name       string
		remoteAddr string
		headers    map[string]string
		want       string
	}{
		{
			name:       "untrusted peer logged as itself",
			remoteAddr: "203.0.113.7:51234",
			headers:    spoofHeaders,
			want:       "from 203.0.113.7 ",
		},
		{
			name:       "client behind trusted proxy logged from XFF",
			remoteAddr: "10.0.0.5:443",
			headers:    map[string]string{"X-Forwarded-For": "6.6.6.6, 198.51.100.20"},
			want:       "from 198.51.100.20 ",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			mw, err := ClientIP([]string{"10.0.0.0/8"})
			if err != nil {
				t.Fatal(err)
			}
			var buf bytes.Buffer
			logger := chimiddleware.RequestLogger(&chimiddleware.DefaultLogFormatter{
				Logger:  log.New(&buf, "", 0),
				NoColor: true,
			})
			h := mw(logger(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {})))

			req := httptest.NewRequest(http.MethodGet, "/", nil)
			req.RemoteAddr = tt.remoteAddr
			for k, v := range tt.headers {
				req.Header.Set(k, v)
			}
			h.ServeHTTP(httptest.NewRecorder(), req)

			line := buf.String()
			if !strings.Contains(line, tt.want) {
				t.Errorf("log line %q does not contain %q", line, tt.want)
			}
			if strings.Contains(line, "6.6.6.6") {
				t.Errorf("log line %q contains spoofed IP", line)
			}
		})
	}
}
