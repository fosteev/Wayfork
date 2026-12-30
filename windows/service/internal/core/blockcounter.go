package core

import (
	"bytes"
	"encoding/json"
	"strings"
	"time"
)

// BlockCounter counts sing-box's own log lines for the block-ads rule — a reject from the
// route rule or a predefined answer from the DNS rule — since local midnight (F18). In
// memory only.
type BlockCounter struct {
	count int
	day   time.Time
}

// IsBlockedLine reports whether line records one blocked flow or lookup.
func IsBlockedLine(line string) bool {
	_, tail, ok := strings.Cut(line, "rule_set="+BlockListRuleSetTag)
	if !ok || len(tail) == 0 || (tail[0] != ' ' && tail[0] != ']') {
		return false
	}
	if strings.HasSuffix(tail, " => reject") {
		return strings.Contains(line, "router: match[") || strings.Contains(line, "router: pre-match[")
	}
	return strings.Contains(line, "dns: match[") &&
		(strings.HasSuffix(tail, " => predefined(NXDOMAIN)") || strings.HasSuffix(tail, " => predefined"))
}

// IsBlockedEvent checks one Clash /logs record. Skip unrelated traffic before decoding
// JSON (sing-box escapes the ">" in "=>"). Never relay or store the payload at Normal.
func IsBlockedEvent(line []byte) bool {
	if !bytes.Contains(line, []byte("rule_set="+BlockListRuleSetTag)) {
		return false
	}
	var entry struct {
		Type    string `json:"type"`
		Payload string `json:"payload"`
	}
	return json.Unmarshal(line, &entry) == nil && entry.Type == "debug" && IsBlockedLine(entry.Payload)
}

// Record counts one match at now.
func (c *BlockCounter) Record(now time.Time) {
	c.rollOver(now)
	c.count++
}

// Value is the count for the day now is in; zero once midnight has passed.
func (c *BlockCounter) Value(now time.Time) int {
	c.rollOver(now)
	return c.count
}

// Reset forgets the count.
func (c *BlockCounter) Reset() { c.count = 0; c.day = time.Time{} }

func (c *BlockCounter) rollOver(now time.Time) {
	y, m, d := now.Date()
	today := time.Date(y, m, d, 0, 0, 0, 0, now.Location())
	if !c.day.Equal(today) {
		c.day = today
		c.count = 0
	}
}
