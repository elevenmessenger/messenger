package cloud

// 🤖 One row of totals per day, for the trend on Eleven's admin. The ledger
// only knows now, so yesterday's number has to be written down. The storage
// meter's sweep does it (every 6 hours, on Carloku by schedule): the last
// sweep of a day is the one that stays. Totals only, never which space.

import (
	"log"
	"time"

	"lchat/internal/cloudreport"
)

// reportDays is how far back the report's daily rows go. The rows themselves
// are kept: a year of them is a few kilobytes.
const reportDays = 100

func (s *server) recordDailyTotals(now time.Time) {
	rep, err := s.report(now)
	if err == nil {
		err = s.db.setDailyTotals(now, cloudreport.Total(rep.Spaces))
	}
	if err != nil {
		log.Printf("cloud: daily totals: %v", err)
	}
}

func (db *store) setDailyTotals(now time.Time, t cloudreport.Totals) error {
	_, err := db.sql.Exec(`INSERT INTO daily_totals (day, teams, people, paying, net_eur_month) VALUES (?, ?, ?, ?, ?)
		ON CONFLICT (day) DO UPDATE SET teams = excluded.teams, people = excluded.people,
		paying = excluded.paying, net_eur_month = excluded.net_eur_month`,
		now.UTC().Format(time.DateOnly), t.Teams, t.People, t.Paying, t.NetEURMonth)
	return err
}

// dailyTotals reads the days since then, oldest first.
func (db *store) dailyTotals(since time.Time) ([]cloudreport.Day, error) {
	rows, err := db.sql.Query(`SELECT day, teams, people, paying, net_eur_month FROM daily_totals
		WHERE day >= ? ORDER BY day`, since.UTC().Format(time.DateOnly))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []cloudreport.Day{}
	for rows.Next() {
		var d cloudreport.Day
		if err := rows.Scan(&d.Day, &d.Teams, &d.People, &d.Paying, &d.NetEURMonth); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}
