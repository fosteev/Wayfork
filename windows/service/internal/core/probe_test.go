package core

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestValidateProbeRequest(t *testing.T) {
	tunnels := map[string]bool{"t1": true}
	groups := map[string]bool{"g1": true}

	v, errKind := ValidateProbeRequest(ProbeRequest{Host: "Example.COM", ExitTag: "direct"}, tunnels, groups)
	if errKind != "" || v.Host != "example.com" || v.ExitTag != "direct" || v.IsGroup || v.ProbeURL() != "https://example.com/" {
		t.Fatalf("direct probe failed: %+v %q", v, errKind)
	}

	v, errKind = ValidateProbeRequest(ProbeRequest{Host: "sub.example.com", ExitTag: "t-t1"}, tunnels, groups)
	if errKind != "" || v.Host != "sub.example.com" || v.ExitTag != "t-t1" || v.IsGroup {
		t.Fatalf("tunnel probe failed: %+v %q", v, errKind)
	}

	v, errKind = ValidateProbeRequest(ProbeRequest{Host: "example.com", ExitTag: "g-g1"}, tunnels, groups)
	if errKind != "" || !v.IsGroup || v.ExitTag != "g-g1" {
		t.Fatalf("group probe failed: %+v %q", v, errKind)
	}

	for _, badHost := range []string{
		"", " ", " example.com", "https://example.com", "example.com/path",
		"example.com:443", "*.example.com", "localhost", "1.1.1.1", "example.com?a=1",
		"-bad.example.com", "bad-.example.com", "a..example.com",
	} {
		if _, kind := ValidateProbeRequest(ProbeRequest{Host: badHost, ExitTag: "direct"}, tunnels, groups); kind != ProbeErrorInvalidHost {
			t.Errorf("expected invalidHost for %q, got %q", badHost, kind)
		}
	}

	for _, badExit := range []string{"", "t-missing", "g-missing", "block", "other", "t-", "g-"} {
		if _, kind := ValidateProbeRequest(ProbeRequest{Host: "example.com", ExitTag: badExit}, tunnels, groups); kind != ProbeErrorInvalidExit {
			t.Errorf("expected invalidExit for %q, got %q", badExit, kind)
		}
	}
}

func TestClassifyProbeFailure(t *testing.T) {
	if kind, _ := ClassifyProbeFailure(504, nil, false, ""); kind != ProbeErrorTimeout {
		t.Fatalf("504 should be timeout, got %q", kind)
	}
	kind, msg := ClassifyProbeFailure(503, []byte(`{"message":"Get https://example.com/: context deadline exceeded"}`), false, "")
	if kind != ProbeErrorTimeout || !strings.Contains(msg, "deadline exceeded") {
		t.Fatalf("deadline body should be timeout, got %q %q", kind, msg)
	}
	kind, msg = ClassifyProbeFailure(503, []byte(`{"message":"connection refused"}`), false, "")
	if kind != ProbeErrorFailed || msg != "connection refused" {
		t.Fatalf("refused should be failed, got %q %q", kind, msg)
	}
	if kind, _ := ClassifyProbeFailure(0, nil, true, "timed out"); kind != ProbeErrorTimeout {
		t.Fatalf("timedOut flag should be timeout, got %q", kind)
	}
}

func TestProbeResultWireJSON(t *testing.T) {
	ok := ProbeSuccess(212, "t1")
	data, err := MarshalWire(ok)
	if err != nil {
		t.Fatal(err)
	}
	var decoded ProbeResult
	if err := json.Unmarshal(data, &decoded); err != nil {
		t.Fatal(err)
	}
	if !decoded.OK || decoded.Milliseconds == nil || *decoded.Milliseconds != 212 || decoded.ActiveMember != "t1" {
		t.Fatalf("unexpected decoded ok: %+v", decoded)
	}

	fail := ProbeFailure(ProbeErrorTimeout, "deadline exceeded")
	data, err = MarshalWire(fail)
	if err != nil {
		t.Fatal(err)
	}
	decoded = ProbeResult{}
	if err := json.Unmarshal(data, &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded.OK || decoded.Error != ProbeErrorTimeout || decoded.Message != "deadline exceeded" {
		t.Fatalf("unexpected decoded fail: %+v", decoded)
	}
}
