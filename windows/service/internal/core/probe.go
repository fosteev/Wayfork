package core

import (
	"encoding/json"
	"fmt"
	"strings"
)

// ProbeErrorKind identifies why an on-demand host probe did not succeed (F14 / L2).
type ProbeErrorKind string

const (
	ProbeErrorInvalidHost ProbeErrorKind = "invalidHost"
	ProbeErrorInvalidExit ProbeErrorKind = "invalidExit"
	ProbeErrorNotRunning  ProbeErrorKind = "notRunning"
	ProbeErrorBusy        ProbeErrorKind = "busy"
	ProbeErrorTimeout     ProbeErrorKind = "timeout"
	ProbeErrorFailed      ProbeErrorKind = "failed"
)

// ProbeRequest asks the service to probe one concrete hostname through one sing-box outbound.
type ProbeRequest struct {
	Host    string `json:"host"`
	ExitTag string `json:"exitTag"`
}

// ProbeResult is the reply from the `probe` RPC.
type ProbeResult struct {
	OK           bool           `json:"ok"`
	Milliseconds *int           `json:"milliseconds,omitempty"`
	ActiveMember string         `json:"activeMember,omitempty"`
	Error        ProbeErrorKind `json:"error,omitempty"`
	Message      string         `json:"message,omitempty"`
}

// ProbeSuccess builds a passing ProbeResult.
func ProbeSuccess(milliseconds int, activeMember string) ProbeResult {
	ms := milliseconds
	return ProbeResult{OK: true, Milliseconds: &ms, ActiveMember: activeMember}
}

// ProbeFailure builds a failing ProbeResult.
func ProbeFailure(kind ProbeErrorKind, message string) ProbeResult {
	return ProbeResult{OK: false, Error: kind, Message: message}
}

// ValidatedProbe is a ProbeRequest whose host and exitTag passed validation.
type ValidatedProbe struct {
	Host    string
	ExitTag string
	IsGroup bool
}

// ProbeURL is the HTTPS URL sing-box requests through ExitTag.
func (v ValidatedProbe) ProbeURL() string {
	return "https://" + v.Host + "/"
}

// ValidateProbeRequest rejects non-hostnames and inactive or unknown exit tags.
func ValidateProbeRequest(
	req ProbeRequest,
	routedTunnels map[string]bool,
	routedGroups map[string]bool,
) (ValidatedProbe, ProbeErrorKind) {
	host, ok := NormalizeProbeHost(req.Host)
	if !ok {
		return ValidatedProbe{}, ProbeErrorInvalidHost
	}
	if req.ExitTag == "direct" {
		return ValidatedProbe{Host: host, ExitTag: "direct"}, ""
	}
	if id, ok := TunnelIDFromOutboundTag(req.ExitTag); ok {
		if !routedTunnels[id] {
			return ValidatedProbe{}, ProbeErrorInvalidExit
		}
		return ValidatedProbe{Host: host, ExitTag: req.ExitTag}, ""
	}
	if id, ok := GroupIDFromOutboundTag(req.ExitTag); ok {
		if !routedGroups[id] {
			return ValidatedProbe{}, ProbeErrorInvalidExit
		}
		return ValidatedProbe{Host: host, ExitTag: req.ExitTag, IsGroup: true}, ""
	}
	return ValidatedProbe{}, ProbeErrorInvalidExit
}

// NormalizeProbeHost validates a concrete ASCII/punycode hostname (no scheme, path, port,
// wildcard, whitespace, single-label name, or IP literal) and returns it lowercased.
func NormalizeProbeHost(raw string) (string, bool) {
	if raw == "" || strings.TrimSpace(raw) != raw {
		return "", false
	}
	if strings.ContainsAny(raw, " \t\r\n/:*?#@") {
		return "", false
	}
	s := strings.ToLower(raw)
	s = strings.TrimSuffix(s, ".")
	if s == "" || len(s) > 253 || strings.HasPrefix(s, ".") {
		return "", false
	}
	labels := strings.Split(s, ".")
	if len(labels) < 2 {
		return "", false
	}
	allNumeric := true
	for _, label := range labels {
		if len(label) == 0 || len(label) > 63 {
			return "", false
		}
		if label[0] == '-' || label[len(label)-1] == '-' {
			return "", false
		}
		for i := 0; i < len(label); i++ {
			c := label[i]
			isDigit := c >= '0' && c <= '9'
			isLower := c >= 'a' && c <= 'z'
			if !isDigit && !isLower && c != '-' {
				return "", false
			}
			if !isDigit {
				allNumeric = false
			}
		}
	}
	if allNumeric {
		return "", false
	}
	return s, true
}

// DecodeClashErrorMessage extracts `{"message": "..."}` from a Clash API error body.
func DecodeClashErrorMessage(body []byte) string {
	if len(body) == 0 {
		return ""
	}
	var decoded struct {
		Message string `json:"message"`
	}
	if err := json.Unmarshal(body, &decoded); err != nil {
		return ""
	}
	return strings.TrimSpace(decoded.Message)
}

// ClassifyProbeFailure maps a Clash API /delay error into a ProbeErrorKind and message.
func ClassifyProbeFailure(statusCode int, body []byte, timedOut bool, fallback string) (ProbeErrorKind, string) {
	bodyMessage := DecodeClashErrorMessage(body)
	detail := bodyMessage
	if detail == "" {
		if statusCode > 0 {
			detail = fmt.Sprintf("http %d", statusCode)
		} else {
			detail = fallback
		}
	}
	if timedOut || statusCode == 504 {
		return ProbeErrorTimeout, detail
	}
	lower := strings.ToLower(bodyMessage)
	if strings.Contains(lower, "timeout") || strings.Contains(lower, "deadline exceeded") {
		return ProbeErrorTimeout, detail
	}
	return ProbeErrorFailed, detail
}
