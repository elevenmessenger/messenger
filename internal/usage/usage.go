// Package usage is the AI-usage report wire format, shared by every hop of
// the usage pipe (#857): the sidecar that counts spend, the instance that
// relays it, and the cloud ledger that records it. Rows are quantities only,
// never content (#668).
package usage

import (
	"fmt"
	"regexp"
)

// Row is the wire shape shared by both hops (sidecar → instance →
// cloud) and the cloud ledger's cell: a (day, model, dimension) quantity.
type Row struct {
	Day       string `json:"day"`
	Model     string `json:"model,omitempty"`
	Dimension string `json:"dimension"`
	Quantity  int64  `json:"quantity"`
}

var dayRe = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}$`)

// dimensions is the closed set a report may carry — additions are a
// deliberate schema decision, not a sidecar deploy detail.
var dimensions = map[string]bool{
	"llm_requests":           true,
	"llm_input_tokens":       true,
	"llm_output_tokens":      true,
	"llm_cache_write_tokens": true,
	"llm_cache_read_tokens":  true,
	"charter_runs":           true,
}

const maxRows = 64

// reportIDRe: the dedupe key a sidecar mints per flush — hex, bounded.
// The ledger records it and drops replays, so an ack lost after a commit
// can't double-count (the sidecar resends the same report verbatim).
var reportIDRe = regexp.MustCompile(`^[0-9a-f]{16,64}$`)

// ValidateReport is shared by the instance relay and the cloud
// ingester, so a report the relay accepts is by construction one the ledger
// accepts.
func ValidateReport(reportID string, rows []Row) error {
	if !reportIDRe.MatchString(reportID) {
		return fmt.Errorf("bad report id")
	}
	if len(rows) == 0 || len(rows) > maxRows {
		return fmt.Errorf("1..%d rows required", maxRows)
	}
	for _, row := range rows {
		switch {
		case !dayRe.MatchString(row.Day):
			return fmt.Errorf("bad day %q", row.Day)
		case !dimensions[row.Dimension]:
			return fmt.Errorf("unknown dimension %q", row.Dimension)
		case len(row.Model) > 128:
			return fmt.Errorf("model too long")
		case row.Quantity <= 0 || row.Quantity > 1e12:
			return fmt.Errorf("bad quantity %d", row.Quantity)
		}
	}
	return nil
}
