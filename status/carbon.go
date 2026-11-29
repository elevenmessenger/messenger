package main

// 🤖 The carbon tally, as three spans and one running estimate.
//
//  1. Built, counted on each computer (27 Jun to 29 Nov 2026, 21:20 UTC,
//     Amadan's ledger-init). The frozen entries of the committed
//     carbon.json, accrued by tools/carbon-tally.mjs from local
//     transcripts: output tokens times a band of 0.1 / 0.55 / 3 mg CO2e per
//     output token. Entries marked "extrapolated" (the first week, and
//     September to October on the main dev machine, whose transcripts were
//     pruned) count as estimated in the months. Kept exactly as published;
//     nothing here recomputes them. Amadan usage at or before the last
//     entry's end is dropped, so the two never overlap.
//  2. The gap, estimated. From the last accrual to the first session
//     Amadan counted (or to now, while it has counted none), the
//     transcripts were pruned before anyone counted them. The estimate is
//     span 1's average daily rate of output tokens (from its first entry to
//     its last), at the same band as span 1, and it is marked "estimated"
//     wherever it appears.
//  3. Counted as it happens, by Amadan (ledger `usage` entries), priced with
//     Amadan's own factor table (internal/carbon, version below): watt-hours
//     per million tokens for each token class, times grid intensity, with
//     one multiplicative band. Paul's call of 2026-11-28 was to adopt that
//     table from ledger-init on rather than keep the old band.
//
// Running the service ("run") is the old box-publisher's model, kept: vCPUs
// times watts per vCPU times 24 h times grid intensity times PUE, plus small
// fixed storage and bot-inference terms. Its inputs are plain config
// (LCHAT_STATUS_RUN_VCPUS, LCHAT_STATUS_RUN_GRID); unset means the page says
// it has not been estimated, never a made-up figure.

import (
	"math"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Amadan's factor table, v1 of 2026-08-30 (amadan internal/carbon,
// site/carbon-factors.json). Copied rather than fetched so a figure on this
// page can always be explained from this file; update it with the version.
const (
	amadanTableVersion = "v1"
	amadanTableDate    = "2026-08-30"
	amadanGridGPerKWh  = 349.667
	amadanBandLow      = 0.2591
	amadanBandHigh     = 16.03
	whInPerM           = 210.0
	whCacheReadPerM    = 21.0
	whCacheNewPerM     = 262.5
	whOutPerM          = 600.0
)

func amadanGrams(in, cacheRead, cacheNew, out int64) float64 {
	wh := (float64(in)*whInPerM + float64(cacheRead)*whCacheReadPerM + float64(cacheNew)*whCacheNewPerM + float64(out)*whOutPerM) / 1e6
	return wh / 1000 * amadanGridGPerKWh
}

// The old band, mg CO2e per output token (overridden by carbon.json's own).
var oldBand = [3]float64{0.1, 0.55, 3}

// Comparisons for the lead. Both are published averages; they are there to
// give a size, not to be precise.
const (
	kgPerPetrolKm = 0.164 // average petrol car, UK DESNZ 2024 conversion factors
	kgPerEUPerson = 19.5  // a day of the average EU footprint, about 7.1 t a year
	poundsPerKg   = 2.20462
	milesPerKm    = 0.621371
	gapRateWindow = 56 * 24 * time.Hour
	handoverSlack = time.Hour
)

type band struct{ Low, Central, High float64 }

func (b band) add(o band) band { return band{b.Low + o.Low, b.Central + o.Central, b.High + o.High} }

type month struct {
	Start              time.Time
	Counted, Estimated float64 // output tokens
	KgCentral          float64
}

type carbonSpan struct {
	From, To time.Time
	Label    string // "Counted on each computer" | "Estimated" | "Counted as it happens"
	Tokens   float64
	Started  bool // false: span 3 before Amadan has counted anything
}

type modelShare struct {
	Model string
	Share float64
}

type runEstimate struct {
	Set      bool
	DailyKg  band
	PerSpace *band
	Vcpus    int
	Grid     string
}

type carbonView struct {
	Total        band
	Tokens       float64 // output tokens, counted + estimated
	CountedTok   float64
	Months       []month
	Spans        []carbonSpan
	Models       []modelShare
	Sessions     int
	LastCounted  time.Time
	Run          runEstimate
	Factors      [3]float64
	AmadanActive bool
}

// spread adds v, evenly over [from, to), into per-month buckets.
func spread(buckets map[time.Time]float64, from, to time.Time, v float64) {
	if !to.After(from) {
		buckets[monthOf(from)] += v
		return
	}
	total := to.Sub(from).Seconds()
	for cur := from; cur.Before(to); {
		next := monthOf(cur).AddDate(0, 1, 0)
		if next.After(to) {
			next = to
		}
		buckets[monthOf(cur)] += v * next.Sub(cur).Seconds() / total
		cur = next
	}
}

func monthOf(t time.Time) time.Time {
	t = t.UTC()
	return time.Date(t.Year(), t.Month(), 1, 0, 0, 0, 0, time.UTC)
}

func (s *Server) carbon() carbonView {
	now := s.now().UTC()
	v := carbonView{Factors: oldBand}
	if f := strings.Fields(s.db.get("carbon.factors")); len(f) == 3 {
		for i := range f {
			if x, err := strconv.ParseFloat(f[i], 64); err == nil {
				v.Factors[i] = x
			}
		}
	}
	counted := map[time.Time]float64{}
	estimated := map[time.Time]float64{}
	kgMonth := map[time.Time]float64{}

	// Span 1: the frozen entries.
	var built []builtEntry
	rows, err := s.db.sql.Query(`SELECT period_start, period_end, source, basis, sessions, output_tokens, kg_low, kg_central, kg_high FROM carbon_built ORDER BY period_start`)
	if err == nil {
		for rows.Next() {
			var e builtEntry
			var st, en int64
			if rows.Scan(&st, &en, &e.Source, &e.Basis, &e.Sessions, &e.OutTokens, &e.KgLow, &e.KgCentral, &e.KgHigh) == nil {
				e.Start, e.End = time.Unix(st, 0).UTC(), time.Unix(en, 0).UTC()
				built = append(built, e)
			}
		}
		rows.Close()
	}
	var builtFrom, builtTo time.Time
	var builtTok float64
	for _, e := range built {
		v.Total = v.Total.add(band{e.KgLow, e.KgCentral, e.KgHigh})
		v.Tokens += float64(e.OutTokens)
		builtTok += float64(e.OutTokens)
		if e.Sessions != nil {
			v.Sessions += *e.Sessions
		}
		if e.Basis == "measured" {
			spread(counted, e.Start, e.End, float64(e.OutTokens))
			v.CountedTok += float64(e.OutTokens)
		} else {
			spread(estimated, e.Start, e.End, float64(e.OutTokens))
		}
		spread(kgMonth, e.Start, e.End, e.KgCentral)
		if builtFrom.IsZero() || e.Start.Before(builtFrom) {
			builtFrom = e.Start
		}
		if e.End.After(builtTo) {
			builtTo = e.End
		}
	}
	if !builtTo.IsZero() {
		v.Spans = append(v.Spans, carbonSpan{From: builtFrom, To: builtTo, Label: "Counted on each computer", Tokens: builtTok, Started: true})
		v.LastCounted = builtTo
	}

	// Span 3 first, because its first entry ends the gap.
	var firstUsage time.Time
	var amadanTok float64
	models := map[string]float64{}
	urows, err := s.db.sql.Query(`SELECT ts, model, tok_in, tok_cache_read, tok_cache_new, tok_out FROM usage ORDER BY ts`)
	if err == nil {
		for urows.Next() {
			var ts, in, cr, cn, out int64
			var model string
			if urows.Scan(&ts, &model, &in, &cr, &cn, &out) != nil {
				continue
			}
			t := time.Unix(ts, 0).UTC()
			// The hand-over: a session that spans Amadan's ledger-init can
			// be synced whole, but anything up to the last built entry was
			// already counted on the computer, so it is not counted twice.
			if !t.After(builtTo) {
				continue
			}
			if firstUsage.IsZero() {
				firstUsage = t
			}
			g := amadanGrams(in, cr, cn, out)
			kg := g / 1000
			v.Total = v.Total.add(band{kg * amadanBandLow, kg, kg * amadanBandHigh})
			v.Tokens += float64(out)
			v.CountedTok += float64(out)
			amadanTok += float64(out)
			counted[monthOf(t)] += float64(out)
			kgMonth[monthOf(t)] += kg
			models[modelFamily(model)] += float64(out)
			if t.After(v.LastCounted) {
				v.LastCounted = t
			}
		}
		urows.Close()
	}
	var amadanSessions int
	_ = s.db.sql.QueryRow(`SELECT COUNT(DISTINCT session) FROM usage`).Scan(&amadanSessions)
	v.Sessions += amadanSessions
	v.AmadanActive = !firstUsage.IsZero()

	// Span 2: the gap.
	if !builtTo.IsZero() {
		gapEnd := now
		if !firstUsage.IsZero() {
			gapEnd = firstUsage
			// A built entry ends at its last message, and Amadan's first
			// counted message follows within a working session: a pause
			// that short is idle time, not a lost record.
			if gapEnd.Sub(builtTo) < handoverSlack {
				gapEnd = builtTo
			}
		}
		if gapEnd.After(builtTo) {
			// The whole record's average rate, not the last few weeks':
			// accrual thinned out from August as machines stopped running
			// the tally, so a recent window would badly understate the gap.
			rate := builtTok / builtTo.Sub(builtFrom).Seconds()
			tok := rate * gapEnd.Sub(builtTo).Seconds()
			kg := band{tok * v.Factors[0] / 1e6, tok * v.Factors[1] / 1e6, tok * v.Factors[2] / 1e6}
			v.Total = v.Total.add(kg)
			v.Tokens += tok
			spread(estimated, builtTo, gapEnd, tok)
			spread(kgMonth, builtTo, gapEnd, kg.Central)
			v.Spans = append(v.Spans, carbonSpan{From: builtTo, To: gapEnd, Label: "Estimated", Tokens: tok, Started: true})
		}
	}
	v.Spans = append(v.Spans, carbonSpan{From: firstUsage, To: now, Label: "Counted as it happens", Tokens: amadanTok, Started: !firstUsage.IsZero()})

	// Months, oldest first, every month from the first to now.
	if !builtFrom.IsZero() {
		for m := monthOf(builtFrom); !m.After(monthOf(now)); m = m.AddDate(0, 1, 0) {
			v.Months = append(v.Months, month{Start: m, Counted: counted[m], Estimated: estimated[m], KgCentral: kgMonth[m]})
		}
	}
	var mt float64
	for _, x := range models {
		mt += x
	}
	for name, x := range models {
		if mt > 0 {
			v.Models = append(v.Models, modelShare{Model: name, Share: x / mt})
		}
	}
	sort.Slice(v.Models, func(a, b int) bool { return v.Models[a].Share > v.Models[b].Share })
	v.Run = s.runEstimate()
	return v
}

func modelFamily(m string) string {
	m = strings.ToLower(m)
	for _, f := range []string{"opus", "sonnet", "haiku", "fable"} {
		if strings.Contains(m, f) {
			return "Claude " + strings.ToUpper(f[:1]) + f[1:]
		}
	}
	if m == "" {
		return "Model not recorded"
	}
	return m
}

// The run model's coefficients (the old publisher's, deploy/status-publish.sh).
const (
	runWLow, runWCentral, runWHigh = 1.5, 3.5, 7.5 // W per vCPU
	runPUE                         = 1.15
)

var runExtras = band{0.0002 + 0.0005, 0.001 + 0.005, 0.003 + 0.05} // storage + bot inference, kg/day

// gridBands are g CO2e/kWh, low (a renewable contract) / central / high.
var gridBands = map[string][3]float64{
	"uk": {0, 210, 280}, "ie": {0, 300, 380}, "fi": {0, 100, 130}, "de": {0, 350, 400},
	"se": {0, 40, 60}, "us": {0, 370, 480},
}

func (s *Server) runEstimate() runEstimate {
	var r runEstimate
	n, err := strconv.Atoi(s.cfg.runVcpus)
	g, ok := gridBands[strings.ToLower(s.cfg.runGrid)]
	if err != nil || n <= 0 || !ok {
		return r
	}
	r.Set, r.Vcpus, r.Grid = true, n, strings.ToUpper(s.cfg.runGrid)
	day := func(w, grid float64) float64 { return float64(n) * w * 24 * grid * runPUE / 1e6 }
	r.DailyKg = band{day(runWLow, g[0]), day(runWCentral, g[1]), day(runWHigh, g[2])}.add(runExtras)
	if spaces, err := strconv.Atoi(s.cfg.runSpaces); err == nil && spaces > 0 {
		f := float64(spaces)
		r.PerSpace = &band{r.DailyKg.Low / f, r.DailyKg.Central / f, r.DailyKg.High / f}
	}
	return r
}

func log2(x float64) float64 { return math.Log2(x) }
