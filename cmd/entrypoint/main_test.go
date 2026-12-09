// SPDX-License-Identifier: AGPL-3.0-only

package main

import (
	"strings"
	"testing"
)

const keyA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

func TestParseKeys(t *testing.T) {
	keyB := strings.Repeat("b", 64)
	got, err := parseKeys(" " + strings.ToUpper(keyA) + ",\n" + keyB + " " + keyA + "\r\n")
	if err != nil || len(got) != 2 || got[0] != keyA || got[1] != keyB {
		t.Fatalf("got %q, %v", got, err)
	}
	if got, err := parseKeys(""); err != nil || len(got) != 0 {
		t.Fatalf("empty: %q, %v", got, err)
	}
	for _, bad := range []string{"abc", keyA + "a", strings.Repeat("g", 64)} {
		if _, err := parseKeys(bad); err == nil {
			t.Errorf("%q: want an error", bad)
		}
	}
}

func TestParsePort(t *testing.T) {
	for in, want := range map[string]int{"": 443, "7448": 7448, "1": 1, "65535": 65535} {
		if got, err := parsePort(in); err != nil || got != want {
			t.Errorf("%q: got %d, %v", in, got, err)
		}
	}
	for _, bad := range []string{"0", "65536", "-1", "x", "443/udp"} {
		if _, err := parsePort(bad); err == nil {
			t.Errorf("%q: want an error", bad)
		}
	}
}

func TestPassLog(t *testing.T) {
	log := "time=x level=INFO msg=identity key=" + keyA + " created=true\nlevel=INFO msg=started\nlast line without newline"
	var out strings.Builder
	var keys []string
	passLog(strings.NewReader(log), &out, func(k string) { keys = append(keys, k) })
	if out.String() != log {
		t.Fatalf("log changed:\n%s", out.String())
	}
	if len(keys) != 1 || keys[0] != keyA {
		t.Fatalf("keys %q", keys)
	}
}

func TestPasteText(t *testing.T) {
	s := pasteText("203.0.113.7", 443, keyA, 2)
	if !strings.Contains(s, "\n    203.0.113.7:443@"+keyA+"\n") || !strings.Contains(s, "UDP port 443") || strings.Contains(s, "Replace") {
		t.Fatal(s)
	}
}

func TestPasteTextWithoutHost(t *testing.T) {
	if s := pasteText(noHost, 7448, keyA, 1); !strings.Contains(s, "Replace "+noHost) {
		t.Fatal(s)
	}
}
