package admin

import (
	"fmt"
	"math"
	"strconv"
	"strings"
	"time"
)

// 🤖 How the pages write numbers, money and dates. Days are UTC days, as they
// are in cloud's report.

// num writes 1264 as 1,264.
func num(n int) string {
	s := strconv.Itoa(n)
	for i := len(s) - 3; i > 0 && s[i-1] != '-'; i -= 3 {
		s = s[:i] + "," + s[i:]
	}
	return s
}

// count is a number with its noun: "1 team", "2,723 people".
func count(n int, one, many string) string {
	if n == 1 {
		return "1 " + one
	}
	return num(n) + " " + many
}

// euro writes whole euros, with cents only under €10, where they matter.
func euro(v float64) string {
	sign := ""
	if v < 0 {
		sign, v = "−", -v
	}
	cents := int(math.Round(v * 100))
	if cents < 1000 && cents%100 != 0 {
		return fmt.Sprintf("%s€%d.%02d", sign, cents/100, cents%100)
	}
	whole := int(math.Round(v))
	if whole == 0 {
		sign = ""
	}
	return sign + "€" + num(whole)
}

func size(b int64) string {
	v, units := float64(b), []string{"KB", "MB", "GB", "TB"}
	unit := "bytes"
	for _, u := range units {
		if v < 1000 { // so 1,020 MB reads as 1 GB
			break
		}
		v, unit = v/1024, u
	}
	if v < 10 && unit != "bytes" {
		return strings.TrimSuffix(strconv.FormatFloat(v, 'f', 1, 64), ".0") + " " + unit
	}
	return strconv.Itoa(int(math.Round(v))) + " " + unit
}

func day(t time.Time) time.Time { return t.UTC().Truncate(24 * time.Hour) }

// date is "4 March", with the year when it isn't this one.
func date(unix int64, now time.Time) string {
	t := time.Unix(unix, 0).UTC()
	if t.Year() != now.UTC().Year() {
		return t.Format("2 January 2006")
	}
	return t.Format("2 January")
}

// shortDate is "4 Mar", for a narrow column.
func shortDate(unix int64, now time.Time) string {
	t := time.Unix(unix, 0).UTC()
	if t.Year() != now.UTC().Year() {
		return t.Format("2 Jan 2006")
	}
	return t.Format("2 Jan")
}

// ago is how long since, in days: "Today", "Yesterday", "6 days ago".
func ago(unix int64, now time.Time) string {
	if unix == 0 {
		return "Never"
	}
	switch d := int(day(now).Sub(day(time.Unix(unix, 0))).Hours() / 24); {
	case d <= 0:
		return "Today"
	case d == 1:
		return "Yesterday"
	default:
		return num(d) + " days ago"
	}
}

// change compares with a month ago: "83 more than a month ago".
func change(now, before float64, write func(float64) string) string {
	switch diff := now - before; {
	case write(math.Abs(diff)) == write(0):
		return "Same as a month ago"
	case diff > 0:
		return write(diff) + " more than a month ago"
	default:
		return write(-diff) + " less than a month ago"
	}
}
