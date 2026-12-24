// 🤖 Package cloudreport is what the cloud provisioner tells Eleven's admin:
// one read-only answer, GET /api/report (internal/cloud/report.go), read by
// internal/admin. The two sides share these types so they can't drift.
//
// It is counts, plans and money, nothing else. The cloud has no message, no
// member's name or address, and no key to give; and who owns a space (the
// home account id in cloud.db) is deliberately left out.
package cloudreport

// Path is where the cloud serves the report.
const Path = "/api/report"

// Report is the whole answer.
type Report struct {
	At     int64   `json:"at"` // when it was made, unix seconds
	Spaces []Space `json:"spaces"`
	Costs  Costs   `json:"costs"`
	// Days is the last few months of totals, oldest first, one row for each
	// UTC day the cloud was awake to count: a day can be missing.
	Days []Day `json:"days"`
}

// Totals is the business in four numbers.
type Totals struct {
	Teams       int     `json:"teams"`  // spaces somebody finished setting up, demos left out
	People      int     `json:"people"` // in those teams
	Paying      int     `json:"paying"`
	NetEURMonth float64 `json:"net_eur_month"`
}

// Day is the totals as they last stood on one UTC day.
type Day struct {
	Day string `json:"day"` // 2006-01-02
	Totals
}

// Total adds the spaces up. The cloud's daily rows and the admin's headline
// numbers both come from here, so a chart's last point matches its tile.
func Total(spaces []Space) Totals {
	var t Totals
	var year float64
	for _, sp := range spaces {
		if !sp.IsTeam() {
			continue
		}
		t.Teams++
		t.People += sp.People
		if sp.Plan == "paid" {
			t.Paying++
			year += sp.NetEURYear
		}
	}
	t.NetEURMonth = year / 12
	return t
}

// IsTeam is false for a demo and for a space nobody finished setting up. A
// space somebody pays for counts either way.
func (sp Space) IsTeam() bool {
	return sp.Plan == "paid" || (sp.SetUp && sp.Plan != "demo")
}

// Space is one space, as its own last report and its billing record describe it.
type Space struct {
	Host string `json:"host"`
	// Name is what the space calls itself; "" when it has no name yet or its
	// admin keeps the name sealed. Fall back to Host.
	Name      string `json:"name,omitempty"`
	CreatedAt int64  `json:"created_at"`
	// Plan is "free", "demo" or "paid"; PlanName is what a paid plan is called.
	Plan     string `json:"plan"`
	PlanName string `json:"plan_name,omitempty"`
	People   int    `json:"people"` // members who aren't bots
	Storage  int64  `json:"storage_bytes"`
	// StorageCap is the plan's ceiling; 0 = none set.
	StorageCap int64 `json:"storage_cap,omitempty"`
	// SetUp is false for a space nobody ever finished setting up.
	SetUp bool `json:"set_up"`
	// ReportedAt is when the space last checked in; 0 = never. It is NOT
	// activity: an awake space reports daily whether or not anyone is there.
	ReportedAt int64 `json:"reported_at,omitempty"`
	// NetEURYear is what the subscription brings in per year after payment
	// fees and VAT; 0 for a space that doesn't pay.
	NetEURYear float64 `json:"net_eur_year,omitempty"`
	PaidUntil  int64   `json:"paid_until,omitempty"`
	Cancelling bool    `json:"cancelling,omitempty"` // ends at PaidUntil
	// PaymentFailedAt is when the current run of failed payments began; 0 = paid up.
	PaymentFailedAt int64 `json:"payment_failed_at,omitempty"`
}

// Costs are estimates: hosting from the declared cost model (docs/free-pool.md),
// AI from metered use priced by the operator's rate book.
type Costs struct {
	HostingEURMonth float64 `json:"hosting_eur_month"`
	AIEURThisMonth  float64 `json:"ai_eur_this_month"` // so far, UTC calendar month
}
