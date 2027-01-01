package config

import (
	"slices"
	"testing"
)

func TestLoad_TrustedProxyCIDRs(t *testing.T) {
	t.Setenv("BRAIN_API_TRUSTED_PROXY_CIDRS", "")
	if got := Load().TrustedProxyCIDRs; len(got) != 0 {
		t.Errorf("TrustedProxyCIDRs = %v, want none trusted by default", got)
	}

	t.Setenv("BRAIN_API_TRUSTED_PROXY_CIDRS", " 172.16.0.0/12, ::1/128 ,")
	got := Load().TrustedProxyCIDRs
	want := []string{"172.16.0.0/12", "::1/128"}
	if !slices.Equal(got, want) {
		t.Errorf("TrustedProxyCIDRs = %v, want %v", got, want)
	}
}
