package main

// 🤖 Formatting for the pages. Every number shown with a label pluralises
// and groups its digits (CLAUDE.md); times are UTC, labelled GMT as the
// design has them.

import (
	"fmt"
	"math"
	"strconv"
	"strings"
	"time"
)

// group writes an integer with thousands separators: 2,417.
func group(n int64) string {
	neg := n < 0
	if neg {
		n = -n
	}
	s := strconv.FormatInt(n, 10)
	var b strings.Builder
	for i, c := range s {
		if i > 0 && (len(s)-i)%3 == 0 {
			b.WriteByte(',')
		}
		b.WriteRune(c)
	}
	if neg {
		return "-" + b.String()
	}
	return b.String()
}

func num(v any) string {
	switch x := v.(type) {
	case int:
		return group(int64(x))
	case int64:
		return group(x)
	case float64:
		return group(int64(math.Round(x)))
	}
	return fmt.Sprint(v)
}

// count is "1 change" / "2 changes" with grouped digits.
func count(n int, one, many string) string {
	if n == 1 {
		return "1 " + one
	}
	return group(int64(n)) + " " + many
}

// plural picks the word alone.
func plural(n int, one, many string) string {
	if n == 1 {
		return one
	}
	return many
}

// pct shows a pass rate: 100%, 99.97%, and never rounds a miss up to 100%.
func pct(f float64) string {
	if f < 0 {
		return "No checks"
	}
	if f >= 1 {
		return "100%"
	}
	v := math.Floor(f*10000) / 100
	return strconv.FormatFloat(v, 'f', 2, 64) + "%"
}

func msText(ms int) string {
	if ms < 0 {
		return "Not known"
	}
	if ms < 1000 {
		return group(int64(ms)) + " ms"
	}
	return strconv.FormatFloat(float64(ms)/1000, 'f', 1, 64) + " s"
}

func hm(t time.Time) string       { return t.UTC().Format("15:04") }
func shortDay(t time.Time) string { return t.UTC().Format("2 Jan") }
func longDate(t time.Time) string { return t.UTC().Format("2 January 2006") }
func dayHM(t time.Time) string    { return t.UTC().Format("2 Jan, 15:04") }

// dayHeading is "Today, Saturday 28 November" / "Friday 27 November" /
// "Tuesday 13 October 2025" in another year.
func dayHeading(t, now time.Time) string {
	t, now = t.UTC(), now.UTC()
	y, m, d := t.Date()
	ny, nm, nd := now.Date()
	s := t.Format("Monday 2 January")
	if y != ny {
		s = t.Format("Monday 2 January 2006")
	}
	if y == ny && m == nm && d == nd {
		return "Today, " + s
	}
	return s
}

// ago is "2 minutes ago", "3 hours ago", "4 days ago".
func ago(t, now time.Time) string {
	if t.IsZero() {
		return "never"
	}
	d := now.Sub(t)
	switch {
	case d < time.Minute:
		return "just now"
	case d < time.Hour:
		return count(int(d.Minutes()), "minute", "minutes") + " ago"
	case d < 48*time.Hour:
		return count(int(d.Hours()), "hour", "hours") + " ago"
	}
	return count(int(d.Hours()/24), "day", "days") + " ago"
}

// span is "38 minutes", "1 hour 12 minutes", "" for under a minute.
func span(a, b time.Time) string {
	mins := int(math.Round(b.Sub(a).Minutes()))
	if mins <= 0 {
		return ""
	}
	if mins < 60 {
		return count(mins, "minute", "minutes")
	}
	h, m := mins/60, mins%60
	s := count(h, "hour", "hours")
	if m > 0 {
		s += " " + count(m, "minute", "minutes")
	}
	return s
}

// kg shows a mass of CO2e sensibly: 312 kg, 4.2 kg, 0.9 kg, 700 g.
func kg(v float64) string {
	switch {
	case v >= 100:
		return group(int64(math.Round(v))) + " kg"
	case v >= 1:
		return strconv.FormatFloat(math.Round(v*10)/10, 'f', -1, 64) + " kg"
	case v >= 0.1:
		return strconv.FormatFloat(math.Round(v*10)/10, 'f', 1, 64) + " kg"
	case v >= 0.001:
		return strconv.FormatFloat(math.Round(v*10000)/10, 'f', -1, 64) + " g"
	}
	return strconv.FormatFloat(math.Round(v*1e5)/100, 'f', -1, 64) + " g"
}

func lb(v float64) string {
	p := v * poundsPerKg
	switch {
	case p >= 100:
		return group(int64(math.Round(p))) + " lb"
	case p >= 1:
		return strconv.FormatFloat(math.Round(p*10)/10, 'f', -1, 64) + " lb"
	}
	return strconv.FormatFloat(p*16, 'f', 2, 64) + " oz"
}

// kgRange is "57 to 1,700 kg": two significant figures, one unit.
func kgRange(lo, hi float64, imperial bool) string {
	f := func(v float64) string {
		if imperial {
			v *= poundsPerKg
		}
		return group(int64(sig2(v)))
	}
	unit := " kg"
	if imperial {
		unit = " lb"
	}
	return f(lo) + " to " + f(hi) + unit
}

func sig2(v float64) float64 {
	if v <= 0 {
		return 0
	}
	mag := math.Pow(10, math.Floor(math.Log10(v))-1)
	return math.Round(v/mag) * mag
}

// tokens is "567 million" / "9.1 million" / "84,000".
func tokens(v float64) string {
	switch {
	case v >= 1e9:
		return strconv.FormatFloat(math.Round(v/1e8)/10, 'f', -1, 64) + " billion"
	case v >= 1e8:
		return group(int64(math.Round(v/1e6))) + " million"
	case v >= 1e6:
		return strconv.FormatFloat(math.Round(v/1e5)/10, 'f', -1, 64) + " million"
	}
	return group(int64(math.Round(v)))
}

// tokShort is a chart label: 131M, 9.1M, 840K.
func tokShort(v float64) string {
	switch {
	case v >= 1e8:
		return group(int64(math.Round(v/1e6))) + "M"
	case v >= 1e6:
		return strconv.FormatFloat(math.Round(v/1e5)/10, 'f', -1, 64) + "M"
	case v >= 1e3:
		return group(int64(math.Round(v/1e3))) + "K"
	}
	return group(int64(math.Round(v)))
}

func firstName(handle string) string {
	if f := strings.Fields(handle); len(f) > 0 {
		return f[0]
	}
	return handle
}

// joinAnd is "a", "a and b", "a, b and c".
func joinAnd(xs []string) string {
	switch len(xs) {
	case 0:
		return ""
	case 1:
		return xs[0]
	}
	return strings.Join(xs[:len(xs)-1], ", ") + " and " + xs[len(xs)-1]
}

func capFirst(s string) string {
	if s == "" {
		return s
	}
	return strings.ToUpper(s[:1]) + s[1:]
}
