package cloud

// 🤖 GET /api/report: the read-only view Eleven's admin draws its pages from
// (internal/cloudreport has the shape and what it leaves out). It has a token
// of its own, LCHAT_CLOUD_REPORT_TOKEN, because the cloud's admin token can
// mint the credentials that create and delete spaces: a break-in at the admin
// site must not reach that far. Unset = the route refuses everyone.

import (
	"net/http"
	"time"

	"lchat/internal/cloudreport"
	"lchat/internal/httpjson"
	"lchat/internal/tokens"
)

func (s *server) reportHandler(w http.ResponseWriter, r *http.Request) {
	if s.reportHash == "" || !tokens.Equal(tokens.Bearer(r), s.reportHash) {
		httpjson.ErrorCode(w, http.StatusUnauthorized, "unauthorized", "bad or missing report token")
		return
	}
	rep, err := s.report(time.Now())
	if err != nil {
		httpjson.ErrorCode(w, http.StatusInternalServerError, "report_failed", "ledger error")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	httpjson.Write(w, http.StatusOK, rep)
}

func (s *server) report(now time.Time) (cloudreport.Report, error) {
	rep := cloudreport.Report{At: now.Unix(), Spaces: []cloudreport.Space{}}
	rows, err := s.db.reportRows()
	if err != nil {
		return rep, err
	}
	pool := make([]poolRow, 0, len(rows))
	for _, row := range rows {
		sp := row.Space
		if sp.Plan == entPaid {
			sp.PlanName = row.tier
			if s.billing != nil {
				if t, ok := s.billing.tier(row.tier); ok && t.Name != "" {
					sp.PlanName = t.Name
				}
			}
			sp.NetEURYear = s.netForTier(row.tier, row.band, row.seats)
		}
		sp.StorageCap = s.capFor(sp.Plan, row.tier, sp.People)
		rep.Spaces = append(rep.Spaces, sp)
		pool = append(pool, poolRow{Entitlement: sp.Plan, StorageBytes: sp.Storage})
	}
	rep.Costs.HostingEURMonth = computePool(s.pool, pool).TotalCostDay * 365 / 12
	use, err := s.db.fleetUsageForMonth(now.UTC().Format("2006-01"))
	if err != nil {
		return rep, err
	}
	rep.Costs.AIEURThisMonth = usageCostEUR(use, s.aiRates)
	rep.Days, err = s.db.dailyTotals(now.AddDate(0, 0, -reportDays))
	return rep, err
}

// reportRow is a space plus what its plan's price is looked up by.
type reportRow struct {
	cloudreport.Space
	tier, band string
	seats      int
}

// reportRows reads every space that has an address. The space's own report
// wins over the meter's reading once there is one; people falls back to
// members for a space last read before the two were counted apart.
func (db *store) reportRows() ([]reportRow, error) {
	rows, err := db.sql.Query(`SELECT host, created_at, entitlement, tier, band, seats, paid_until,
		cancel_at_period_end, payment_failed_at, reported_at, reported_name,
		CASE WHEN reported_at > 0 THEN COALESCE(NULLIF(reported_people, 0), reported_members) ELSE members END,
		CASE WHEN reported_at > 0 THEN reported_storage ELSE storage_bytes END,
		CASE WHEN reported_at > 0 THEN reported_setup ELSE setup_complete END
		FROM spaces WHERE host IS NOT NULL ORDER BY created_at DESC, id DESC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []reportRow
	for rows.Next() {
		var r reportRow
		if err := rows.Scan(&r.Host, &r.CreatedAt, &r.Plan, &r.tier, &r.band, &r.seats, &r.PaidUntil,
			&r.Cancelling, &r.PaymentFailedAt, &r.ReportedAt, &r.Name, &r.People, &r.Storage, &r.SetUp); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

func (db *store) migrateReport() error {
	if _, err := db.sql.Exec(`CREATE TABLE IF NOT EXISTS daily_totals (
		day TEXT PRIMARY KEY, teams INTEGER NOT NULL, people INTEGER NOT NULL,
		paying INTEGER NOT NULL, net_eur_month REAL NOT NULL)`); err != nil {
		return err
	}
	if has, err := db.spacesHasColumn("payment_failed_at"); err != nil {
		return err
	} else if !has {
		if _, err := db.sql.Exec(`ALTER TABLE spaces ADD COLUMN payment_failed_at INTEGER NOT NULL DEFAULT 0`); err != nil {
			return err
		}
	}
	// The space's public name, from its own report; '' = unnamed or sealed.
	if has, err := db.spacesHasColumn("reported_name"); err != nil || has {
		return err
	}
	_, err := db.sql.Exec(`ALTER TABLE spaces ADD COLUMN reported_name TEXT NOT NULL DEFAULT ''`)
	return err
}

// setPaymentFailed notes when a run of failed payments began (Stripe says
// past_due, and says so again on every retry), or clears it.
func (db *store) setPaymentFailed(id int64, failed bool, now int64) error {
	if !failed {
		now = 0
	}
	_, err := db.sql.Exec(`UPDATE spaces SET payment_failed_at =
		CASE WHEN ? > 0 AND payment_failed_at > 0 THEN payment_failed_at ELSE ? END WHERE id = ?`, now, now, id)
	return err
}
