package core

import (
	"fmt"
	"net/netip"
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"unicode"
)

// MaxProbeURLBytes is the maximum UTF-8 byte length for a custom probe URL (D4).
const MaxProbeURLBytes = 256

var tunnelIDPattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

// ValidatePlan checks all untrusted runtime-plan fields before the service writes files or
// starts children (docs/design/08-windows.md, "Components and trust boundary").
// ValidateOptions carries what the validator needs from the service's own environment.
type ValidateOptions struct {
	// The service's own `rulesets\block-ads.srs`; a binary rule-set anywhere else is refused.
	BlockListPath string
	// Existence check for that file; nil skips it (tests).
	FileExists func(path string) bool
}

// ValidatePlan is ValidatePlanWith without a block list (any binary rule-set is refused).
func ValidatePlan(plan RuntimePlan) *DaemonError {
	return ValidatePlanWith(plan, ValidateOptions{})
}

// ValidatePlanWith enforces the plan limits (docs/design/00-architecture.md, rule 4).
func ValidatePlanWith(plan RuntimePlan, options ValidateOptions) *DaemonError {
	if plan.Version != PlanVersion {
		return ErrPlanInvalid(fmt.Sprintf(
			"unsupported plan version %d (expected %d)", plan.Version, PlanVersion,
		))
	}
	if err := validateText(plan.SingBox.Config, SingBoxConfig, false); err != nil {
		return err
	}
	for name, contents := range plan.SingBox.RuleSets {
		id, isTunnelRuleSet := RuleSetID(name)
		if name != DirectRuleSet && name != DirectIPRuleSet && name != DirectTCPRuleSet &&
			name != DirectUDPRuleSet && !IsRowRuleSet(name) && (!isTunnelRuleSet || !IsTunnelID(id)) {
			return ErrPlanInvalid(fmt.Sprintf(
				"rule-set file name %q is not rules-r-<id>.json, rules-t-<id>.json, rules-t-<id>-ip.json, -tcp.json or -udp.json, their rules-g- twins, %s, %s, %s or %s",
				name, DirectRuleSet, DirectIPRuleSet, DirectTCPRuleSet, DirectUDPRuleSet,
			))
		}
		if err := validateText(contents, name, false); err != nil {
			return err
		}
	}
	// F18: a binary rule-set may only be the service's own bundled block list.
	for _, path := range plan.SingBox.BinaryRuleSetPaths() {
		if path != options.BlockListPath {
			return ErrPlanInvalid(fmt.Sprintf("rule-set path %q is not the bundled block list", path))
		}
		if options.FileExists != nil && !options.FileExists(path) {
			return ErrPlanInvalid("block list missing at " + path + " — reinstall Wayfork")
		}
	}
	// F17: loopback only, sane ports, one per tunnel or group, tags of our shape.
	proxyPorts := map[int]struct{}{}
	proxyExits := map[string]struct{}{}
	for _, inbound := range plan.SingBox.LocalProxyInbounds() {
		if inbound.Listen != LocalProxyListenAddress {
			return ErrPlanInvalid(fmt.Sprintf("inbound %s listens on %s, not loopback", inbound.Tag, inbound.Listen))
		}
		if inbound.Port < 1024 || inbound.Port > 65535 {
			return ErrPlanInvalid(fmt.Sprintf("inbound %s port %d is out of range", inbound.Tag, inbound.Port))
		}
		if _, exists := proxyPorts[inbound.Port]; exists {
			return ErrPlanInvalid(fmt.Sprintf("port %d is used by two inbounds", inbound.Port))
		}
		proxyPorts[inbound.Port] = struct{}{}
		exitID, ok := inbound.ExitID()
		if !ok || !IsTunnelID(exitID) {
			return ErrPlanInvalid(fmt.Sprintf("inbound tag %q is not proxy-t-<id> or proxy-g-<id>", inbound.Tag))
		}
		if _, exists := proxyExits[exitID]; exists {
			return ErrPlanInvalid("tunnel or group " + exitID + " has two local proxy ports")
		}
		proxyExits[exitID] = struct{}{}
	}
	if len(plan.OpenVPN) > MaxTunnels {
		return ErrPlanInvalid(fmt.Sprintf(
			"%d OpenVPN tunnels exceed the limit of %d", len(plan.OpenVPN), MaxTunnels,
		))
	}
	ids := make(map[string]struct{}, len(plan.OpenVPN))
	interfaces := make(map[string]struct{}, len(plan.OpenVPN))
	for _, runtime := range plan.OpenVPN {
		if !IsTunnelID(runtime.ID) {
			return ErrPlanInvalid(fmt.Sprintf("tunnel id %q is not a lowercase UUID", runtime.ID))
		}
		if _, exists := ids[runtime.ID]; exists {
			return ErrPlanInvalid("duplicate tunnel id " + runtime.ID)
		}
		ids[runtime.ID] = struct{}{}
		if !IsAdapterName(runtime.Interface) {
			return ErrPlanInvalid(fmt.Sprintf(
				"interface %q of tunnel %s is not one of Wayfork-1…Wayfork-32",
				runtime.Interface, runtime.ID,
			))
		}
		if _, exists := interfaces[runtime.Interface]; exists {
			return ErrPlanInvalid("interface " + runtime.Interface + " is used twice")
		}
		interfaces[runtime.Interface] = struct{}{}
		if err := validateText(runtime.Config, OpenVPNConfig(runtime.ID), false); err != nil {
			return err
		}
		if runtime.Credentials != nil {
			if err := validateText(runtime.Credentials.Username, "username of "+runtime.ID, true); err != nil {
				return err
			}
			if err := validateText(runtime.Credentials.Password, "password of "+runtime.ID, true); err != nil {
				return err
			}
		}
		if runtime.KeyPassphrase != nil {
			if err := validateText(*runtime.KeyPassphrase, "key passphrase of "+runtime.ID, true); err != nil {
				return err
			}
		}
	}
	if plan.ProbeURL != "" {
		if _, err := ValidateProbeURL(plan.ProbeURL); err != nil {
			return ErrPlanInvalid("probeURL is invalid: " + err.Error())
		}
	}
	policyIDs := make([]string, 0, len(plan.GroupPolicies))
	for id := range plan.GroupPolicies {
		policyIDs = append(policyIDs, id)
	}
	sort.Strings(policyIDs)
	for _, id := range policyIDs {
		if !IsTunnelID(id) {
			return ErrPlanInvalid(fmt.Sprintf("groupPolicies key %q is not a lowercase UUID", id))
		}
		policy := plan.GroupPolicies[id]
		if policy != "fastest" && policy != "firstLive" {
			return ErrPlanInvalid(fmt.Sprintf("groupPolicies value %q for %s is not \"fastest\" or \"firstLive\"", policy, id))
		}
	}
	return nil
}

// ValidateProbeURL validates a custom HTTPS probe URL per D4 and returns the normalized
// string (outer whitespace trimmed, scheme lowercased to https://, path and query case
// preserved).
func ValidateProbeURL(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", fmt.Errorf("enter an HTTPS URL")
	}
	if len(trimmed) > MaxProbeURLBytes {
		return "", fmt.Errorf("probe URL must be %d bytes or fewer", MaxProbeURLBytes)
	}
	for i := 0; i < len(trimmed); i++ {
		b := trimmed[i]
		if b <= 0x1F || b == 0x7F {
			return "", fmt.Errorf("probe URL must not contain whitespace or control characters")
		}
	}
	for _, r := range trimmed {
		if unicode.IsSpace(r) {
			return "", fmt.Errorf("probe URL must not contain whitespace or control characters")
		}
	}
	if strings.ContainsRune(trimmed, '#') {
		return "", fmt.Errorf("probe URL must not contain a # fragment")
	}
	schemeEnd := strings.Index(trimmed, "://")
	if schemeEnd < 0 {
		return "", fmt.Errorf("probe URL must start with https://")
	}
	if strings.ToLower(trimmed[:schemeEnd]) != "https" {
		return "", fmt.Errorf("probe URL must start with https://")
	}
	afterScheme := trimmed[schemeEnd+3:]
	authorityEnd := strings.IndexAny(afterScheme, "/?")
	if authorityEnd < 0 {
		authorityEnd = len(afterScheme)
	}
	authority := afterScheme[:authorityEnd]
	normalized := "https://" + afterScheme

	if strings.ContainsRune(authority, '@') {
		return "", fmt.Errorf("probe URL must not contain a username or password")
	}
	if strings.ContainsRune(authority, '\\') {
		return "", fmt.Errorf("probe URL host is invalid")
	}
	if authority == "" {
		return "", fmt.Errorf("probe URL must include a host")
	}
	if strings.HasPrefix(authority, "[") {
		closeBracket := strings.IndexRune(authority, ']')
		if closeBracket < 0 {
			return "", fmt.Errorf("probe URL host is invalid")
		}
		ipv6Host := authority[1:closeBracket]
		if ipv6Host == "" || !isValidProbeIPv6(ipv6Host) {
			return "", fmt.Errorf("probe URL host is invalid")
		}
		tail := authority[closeBracket+1:]
		if tail != "" {
			if !strings.HasPrefix(tail, ":") {
				return "", fmt.Errorf("probe URL host is invalid")
			}
			if !isValidProbePort(tail[1:]) {
				return "", fmt.Errorf("probe URL port must be between 1 and 65535")
			}
		}
	} else {
		if strings.ContainsAny(authority, "[]") {
			return "", fmt.Errorf("probe URL host is invalid")
		}
		if colon := strings.IndexRune(authority, ':'); colon >= 0 {
			host := authority[:colon]
			if host == "" {
				return "", fmt.Errorf("probe URL must include a host")
			}
			portText := authority[colon+1:]
			if strings.ContainsRune(portText, ':') {
				return "", fmt.Errorf("probe URL host is invalid")
			}
			if !isValidProbePort(portText) {
				return "", fmt.Errorf("probe URL port must be between 1 and 65535")
			}
		}
	}
	parsed, err := url.Parse(normalized)
	if err != nil || parsed.Scheme != "https" || parsed.Hostname() == "" || parsed.User != nil || parsed.Fragment != "" {
		return "", fmt.Errorf("enter a valid HTTPS URL")
	}
	return normalized, nil
}

func isValidProbePort(text string) bool {
	if text == "" {
		return false
	}
	for i := 0; i < len(text); i++ {
		if text[i] < '0' || text[i] > '9' {
			return false
		}
	}
	port, err := strconv.Atoi(text)
	return err == nil && port >= 1 && port <= 65535
}

func isValidProbeIPv6(host string) bool {
	addr, err := netip.ParseAddr(host)
	return err == nil && addr.Is6() && addr.Zone() == ""
}

// IsRowRuleSet permits only an exact lowercase UUID row filename, never paths or suffixes.
func IsRowRuleSet(name string) bool {
	const prefix = "rules-r-"
	const suffix = ".json"
	return strings.HasPrefix(name, prefix) && strings.HasSuffix(name, suffix) &&
		IsTunnelID(strings.TrimSuffix(strings.TrimPrefix(name, prefix), suffix))
}

// RuleSetID extracts the tunnel or group ID from rules-t-<id>.json, rules-t-<id>-ip.json,
// the F23 rules-t-<id>-tcp.json / -udp.json and their rules-g- twins (F16).
func RuleSetID(fileName string) (string, bool) {
	var prefix string
	for _, candidate := range []string{"rules-t-", "rules-g-"} {
		if strings.HasPrefix(fileName, candidate) {
			prefix = candidate
		}
	}
	if prefix == "" || !strings.HasSuffix(fileName, ".json") {
		return "", false
	}
	id := strings.TrimSuffix(strings.TrimPrefix(fileName, prefix), ".json")
	for _, suffix := range ruleSetSuffixes {
		if strings.HasSuffix(id, suffix) {
			id = strings.TrimSuffix(id, suffix)
			break
		}
	}
	if id == "" {
		return "", false
	}
	return id, true
}

// IsTunnelID reports whether id is a lowercase hyphenated UUID.
func IsTunnelID(id string) bool {
	return len(id) == 36 && tunnelIDPattern.MatchString(id)
}

func validateText(text, name string, allowEmpty bool) *DaemonError {
	bytes := len([]byte(text))
	if bytes > MaxConfigBytes {
		return ErrPlanInvalid(fmt.Sprintf("%s is %d bytes, limit %d", name, bytes, MaxConfigBytes))
	}
	if !allowEmpty && bytes == 0 {
		return ErrPlanInvalid(name + " is empty")
	}
	if strings.IndexByte(text, 0) >= 0 {
		return ErrPlanInvalid(name + " contains a NUL byte")
	}
	return nil
}

// ruleSetSuffixes are the route-only twins of a tunnel's or group's domain rule-set: IP
// ranges (F11) and the app and IP rules narrowed to one transport (F23).
var ruleSetSuffixes = []string{"-ip", "-tcp", "-udp"}

// isRouteOnlyRuleSet reports whether a rules-t-/rules-g- file name is one of the twins, not
// the tunnel's or group's own domain rule-set.
func isRouteOnlyRuleSet(name string) bool {
	base := strings.TrimSuffix(name, ".json")
	for _, suffix := range ruleSetSuffixes {
		if strings.HasSuffix(base, suffix) {
			return true
		}
	}
	return false
}
