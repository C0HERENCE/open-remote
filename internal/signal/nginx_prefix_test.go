package signal

import (
	"os"
	"regexp"
	"strings"
	"testing"
)

// Check the template against the actual embedded assets. This models the
// literal substitutions used here, not the full NGINX response filter.
func TestNginxPrefixFilters(t *testing.T) {
	data, err := os.ReadFile("../../deploy/open-remote.nginx.conf.template")
	if err != nil {
		t.Fatal(err)
	}
	const prefix = "/nested/test"
	conf := strings.ReplaceAll(string(data), "__PREFIX__", prefix[1:])
	for _, directive := range []string{"sub_filter_once off;", "sub_filter_types application/javascript text/javascript;", "location ^~ " + prefix + "/", "proxy_pass http://127.0.0.1:__SIGNAL_PORT__/;"} {
		if !strings.Contains(conf, directive) {
			t.Errorf("missing %q", directive)
		}
	}
	rules := regexp.MustCompile("(?m)^\\s*sub_filter\\s+'([^']+)'\\s+'([^']+)';").FindAllStringSubmatch(conf, -1)
	var pairs []string
	for _, rule := range rules {
		pairs = append(pairs, rule[1], rule[2])
	}
	filter := strings.NewReplacer(pairs...)
	attr := regexp.MustCompile(`(?i)\b(?:href|src)\s*=\s*["'](/[^"']*)["']`)
	fetch := regexp.MustCompile(`\bfetch\s*\(`)
	for _, name := range []string{"index.html", "admin.html", "authorize.html", "admin.js", "authorize.js"} {
		t.Run(name, func(t *testing.T) {
			raw, err := webFiles.ReadFile("web/" + name)
			if err != nil {
				t.Fatal(err)
			}
			before := string(raw)
			after := filter.Replace(before)
			if strings.HasSuffix(name, ".js") {
				n := len(fetch.FindAllString(before, -1))
				if n == 0 || strings.Count(after, `fetch("`+prefix+`" + path,`) != n {
					t.Fatal("check that every API fetch uses the configured prefix")
				}
				return
			}
			original := attr.FindAllStringSubmatch(before, -1)
			updated := attr.FindAllStringSubmatch(after, -1)
			if len(original) == 0 || len(original) != len(updated) {
				t.Fatal("unexpected asset link count")
			}
			for i, a := range original {
				if got, want := updated[i][1], prefix+a[1]; got != want {
					t.Errorf("asset URL %q, want %q", got, want)
				}
			}
		})
	}
}
