package core

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// BlockListURL is where updates of the block list (F18) come from: the list publisher's
// own repository, the same source the build pins a commit of (scripts/versions.env,
// BLOCKLIST_URL; a test keeps the two in step). The client cannot change it
// (docs/design/08-windows.md, "Block list updates").
const BlockListURL = "https://raw.githubusercontent.com/sjhgvr/oisd/main/domainswild2_small.txt"

// Limits of a downloaded list. A file outside them is not the list we expect (an error
// page, a truncated transfer, a format change) and the current list stays.
const (
	MaxBlockListBytes   = 32 << 20
	MinBlockListEntries = 10_000
	MaxBlockListEntries = 1_000_000
)

// BlockListFile is the compiled block list in use, in run\, and BlockListInfoFile its
// sidecar.
const (
	BlockListFile     = "block-ads.srs"
	BlockListInfoFile = "block-ads.json"
)

// BlockListUpdateInterval is the time from one successful daily check to the next.
const BlockListUpdateInterval = 24 * time.Hour

// isBlockListFile keeps the downloaded list through the cleanup of run\ (IsTransient), and
// the working files of an update beside it: Turn Off cleans up while one may run.
func isBlockListFile(name string) bool {
	return strings.HasPrefix(name, "block-ads.")
}

// BlockListSidecar describes a compiled block list (`block-ads.json`, the same keys the
// build's scripts write, plus the two times the service adds).
type BlockListSidecar struct {
	Name      string     `json:"name,omitempty"`
	Homepage  string     `json:"homepage,omitempty"`
	License   string     `json:"license,omitempty"`
	Commit    string     `json:"commit,omitempty"`
	Version   string     `json:"version,omitempty"`
	Entries   int        `json:"entries,omitempty"`
	UpdatedAt *Timestamp `json:"updatedAt,omitempty"`
	CheckedAt *Timestamp `json:"checkedAt,omitempty"`
}

// ParsedBlockList is a downloaded list that passed the format checks.
type ParsedBlockList struct {
	Version string
	// Entries block a host and everything below it.
	Entries []string
}

// Count is how many hosts the list blocks.
func (l ParsedBlockList) Count() int { return len(l.Entries) }

var (
	blockListEntry   = regexp.MustCompile(`^[a-z0-9_-]+(\.[a-z0-9_-]+)+$`)
	blockListVersion = regexp.MustCompile(`^# Version:\s*([0-9]{1,32})\s*$`)
	blockListCount   = regexp.MustCompile(`^# Entries:\s*([0-9]{1,7})\s*$`)
)

// ParseBlockList reads the plain-domain flavour of the list: `#` comments with a
// `# Version:` and an `# Entries:` line, then one host name per line.
func ParseBlockList(data []byte) (ParsedBlockList, error) {
	var list ParsedBlockList
	declared := 0
	if len(data) > MaxBlockListBytes {
		return list, errors.New("the file is too large")
	}
	scanner := bufio.NewScanner(bytes.NewReader(data))
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		switch {
		case line == "":
		case strings.HasPrefix(line, "#"):
			if match := blockListVersion.FindStringSubmatch(line); match != nil && list.Version == "" {
				list.Version = match[1]
			}
			if match := blockListCount.FindStringSubmatch(line); match != nil && declared == 0 {
				declared, _ = strconv.Atoi(match[1])
			}
		// A single label would block a whole top-level domain: refused with the rest.
		case len(line) > 253 || !blockListEntry.MatchString(line):
			return list, fmt.Errorf("unexpected line %q", truncate(line, 60))
		default:
			list.Entries = append(list.Entries, line)
		}
	}
	if err := scanner.Err(); err != nil {
		return list, err
	}
	if list.Version == "" {
		return list, errors.New("the file has no version line")
	}
	// The header says how many entries follow; fewer means the transfer was cut.
	if len(list.Entries) != declared {
		return list, fmt.Errorf("incomplete: %d of %d entries", len(list.Entries), declared)
	}
	if len(list.Entries) < MinBlockListEntries || len(list.Entries) > MaxBlockListEntries {
		return list, fmt.Errorf("unexpected number of entries: %d", len(list.Entries))
	}
	return list, nil
}

func truncate(text string, limit int) string {
	if len(text) <= limit {
		return text
	}
	return text[:limit] + "…"
}

// NewerBlockList reports whether version a is newer than b. Versions are digit strings
// of a date and time; an unknown (empty) one is the oldest.
func NewerBlockList(a, b string) bool {
	if len(a) != len(b) {
		return len(a) > len(b)
	}
	return a > b
}

// BlockListSource renders the sing-box source rule-set the list is compiled from.
func BlockListSource(list ParsedBlockList) ([]byte, error) {
	return MarshalWire(map[string]any{"version": 3, "rules": []any{map[string]any{"domain_suffix": list.Entries}}})
}

// ReplaceRuleSetPath points every local rule-set at `from` in a sing-box config to `to`.
// A config without such a rule-set comes back unchanged.
func ReplaceRuleSetPath(config, from, to string) (string, error) {
	decoder := json.NewDecoder(strings.NewReader(config))
	decoder.UseNumber()
	var root map[string]any
	if err := decoder.Decode(&root); err != nil {
		return "", fmt.Errorf("sing-box config is not a JSON object: %w", err)
	}
	route, _ := root["route"].(map[string]any)
	ruleSets, _ := route["rule_set"].([]any)
	changed := false
	for _, value := range ruleSets {
		if ruleSet, ok := value.(map[string]any); ok && ruleSet["path"] == from {
			ruleSet["path"] = to
			changed = true
		}
	}
	if !changed {
		return config, nil
	}
	out, err := MarshalWire(root)
	if err != nil {
		return "", fmt.Errorf("re-encoding the sing-box config: %w", err)
	}
	return string(out), nil
}

// BlockListStatus answers `getBlockList`: the list in use.
type BlockListStatus struct {
	Available bool `json:"available"`
	BlockListSidecar
}

// DueForUpdate reports whether the daily check should look for a newer list at `now`. A
// check dated in the future (the clock was wrong) must not put updates off until then,
// hence Abs.
func (s BlockListStatus) DueForUpdate(now time.Time) bool {
	if !s.Available {
		return false
	}
	return s.CheckedAt == nil || now.Sub(s.CheckedAt.Time).Abs() >= BlockListUpdateInterval
}

// BlockListDaily are the params of `setBlockListDaily`: whether the service updates the
// list daily, that is, blocking and the daily update are both on.
type BlockListDaily struct {
	Enabled bool `json:"enabled"`
}

// BlockListUpdateResult answers `updateBlockList` and `setBlockListDaily`. On failure
// Error says why and Status still describes the list that stays in use.
type BlockListUpdateResult struct {
	Changed bool            `json:"changed"`
	Error   string          `json:"error,omitempty"`
	Status  BlockListStatus `json:"status"`
}
