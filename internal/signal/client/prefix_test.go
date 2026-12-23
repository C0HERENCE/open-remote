package client

import "testing"

func TestProxyPrefix(t *testing.T) {
	for _, base := range []string{"", "/custom", "/nested/test", "/group/a_b/dev-1"} {
		got, err := Endpoint("https://example.com"+base+"/", "controller")
		if err != nil || got != "wss://example.com"+base+"/api/controller" {
			t.Fatalf("unexpected endpoint %q: %v", got, err)
		}
	}
}
