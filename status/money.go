package main

// 🤖 The money pages: income and spending (/books), the cost model behind
// the prices (/economics) and the funding model (/funding). Their data is
// what the old pages read: books.json as elevenbox last published it (the
// archive copy, refreshed by the import), and the committed economics.json,
// funding.json and waterfall.js.
//
// The privacy line from docs/status.md holds here as it did there: income is
// totals only, never a payer; spending is itemised by provider, each in its
// own billing currency and never converted.

import (
	"io/fs"
	"math"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// money writes cents in a currency the way a person reads it: €5.33,
// $2,807.00. Amounts are never converted between currencies.
func money(cents int64, cur string) string {
	return moneyFmt(cents, cur, true)
}

// moneyWhole drops the cents: €300,000.
func moneyWhole(cents int64, cur string) string {
	return moneyFmt(cents, cur, false)
}

func moneyFmt(cents int64, cur string, withCents bool) string {
	sym := map[string]string{"eur": "€", "usd": "$", "gbp": "£"}[strings.ToLower(cur)]
	if sym == "" {
		sym = strings.ToUpper(cur) + " "
	}
	neg := cents < 0
	if neg {
		cents = -cents
	}
	var s string
	if withCents {
		s = sym + group(cents/100) + "." + strconv.FormatInt(100+cents%100, 10)[1:]
	} else {
		s = sym + group(int64(math.Round(float64(cents)/100)))
	}
	if neg {
		return "-" + s
	}
	return s
}

// gbText is storage in the unit it reads best in: 31 GB, 1.9 TB.
func gbText(gb float64) string {
	if gb >= 1000 {
		return strconv.FormatFloat(math.Round(gb/100)/10, 'f', -1, 64) + " TB"
	}
	return strconv.FormatFloat(math.Round(gb*10)/10, 'f', -1, 64) + " GB"
}

// ---- books --------------------------------------------------------------------

type tierCount struct {
	Name  string
	Count int
	Share float64
}

type expenseLine struct{ Provider, Period, Amount string }

type booksView struct {
	Has, Available  bool
	AsOf            time.Time
	Month           string
	Active          int
	MRR, Collected  string
	Tiers           []tierCount
	Connect         bool
	GMV, Commission string
	Expenses        []expenseLine
	Totals          []string
	Old             bool
}

// tierName turns a price-book key into the name the price book uses.
func tierName(key string) string {
	base, period, _ := strings.Cut(key, "-")
	name := map[string]string{"family": "Family", "friends": "Community & Friends", "business": "Business", "free": "Free"}[base]
	if name == "" {
		return key
	}
	switch period {
	case "year":
		name += ", yearly"
	case "month":
		name += ", monthly"
	}
	return name
}

var providerNames = map[string]string{
	"aws": "AWS", "hetzner": "Hetzner", "anthropic": "Anthropic API", "claude.ai": "claude.ai",
	"dnsimple": "DNSimple", "apple": "Apple Developer", "carloku": "Carloku", "stripe": "Stripe",
}

func (s *Server) booksPage(w http.ResponseWriter, r *http.Request) {
	var d struct {
		Generated     string `json:"generated_at"`
		Available     bool   `json:"available"`
		Currency      string `json:"currency"`
		Month         string `json:"month"`
		Subscriptions struct {
			Active int `json:"active"`
			ByTier []struct {
				Tier  string `json:"tier"`
				Count int    `json:"count"`
			} `json:"by_tier"`
		} `json:"subscriptions"`
		MRR       int64 `json:"mrr_cents"`
		Collected int64 `json:"collected_month_cents"`
		Connect   *struct {
			GMV        int64 `json:"gmv_month_cents"`
			Commission int64 `json:"commission_month_cents"`
		} `json:"connect"`
		Expenses struct {
			Providers []struct {
				Provider string `json:"provider"`
				Currency string `json:"currency"`
				MTD      *int64 `json:"month_to_date_cents"`
				Monthly  *int64 `json:"monthly_cents"`
				Yearly   *int64 `json:"yearly_cents"`
				ToDate   *int64 `json:"to_date_cents"`
			} `json:"providers"`
		} `json:"expenses"`
	}
	var v booksView
	if s.readData("books.json", &d) {
		v.Has, v.Available = true, d.Available
		v.AsOf = parseWhen(d.Generated)
		v.Old = !v.AsOf.IsZero() && s.now().Sub(v.AsOf) > 36*time.Hour
		if m, err := time.Parse("2006-01", d.Month); err == nil {
			v.Month = m.Format("January")
		}
		cur := d.Currency
		if cur == "" {
			cur = "eur"
		}
		v.Active, v.MRR, v.Collected = d.Subscriptions.Active, money(d.MRR, cur), money(d.Collected, cur)
		max := 1
		for _, t := range d.Subscriptions.ByTier {
			if t.Count > max {
				max = t.Count
			}
		}
		for _, t := range d.Subscriptions.ByTier {
			v.Tiers = append(v.Tiers, tierCount{Name: tierName(t.Tier), Count: t.Count, Share: float64(t.Count) / float64(max)})
		}
		if d.Connect != nil {
			v.Connect, v.GMV, v.Commission = true, money(d.Connect.GMV, cur), money(d.Connect.Commission, cur)
		}
		totals := map[string]int64{}
		var order []string
		for _, p := range d.Expenses.Providers {
			// Each provider is shown as it bills: a yearly fee is never
			// divided into a made-up monthly one.
			var amt *int64
			period := ""
			switch {
			case p.MTD != nil:
				amt, period = p.MTD, "Month to date"
			case p.Monthly != nil:
				amt, period = p.Monthly, "Monthly, flat"
			case p.Yearly != nil:
				amt, period = p.Yearly, "Yearly"
			case p.ToDate != nil:
				amt, period = p.ToDate, "To date, approximate"
			}
			if amt == nil {
				continue
			}
			c := strings.ToLower(p.Currency)
			if c == "" {
				c = "eur"
			}
			if _, ok := totals[c]; !ok {
				order = append(order, c)
			}
			totals[c] += *amt
			name := providerNames[p.Provider]
			if name == "" {
				name = p.Provider
			}
			v.Expenses = append(v.Expenses, expenseLine{Provider: name, Period: period, Amount: money(*amt, c)})
		}
		for _, c := range order {
			v.Totals = append(v.Totals, money(totals[c], c))
		}
	}
	s.render(w, http.StatusOK, "books", "Income and spending, Eleven status", "books", v)
}

// ---- economics ----------------------------------------------------------------

type econRow struct{ Cells []string }

type economicsView struct {
	Has                    bool
	AsOf                   time.Time
	Prices, Storage, Rates []econRow
	Estimates              []econRow
	Quota                  int
}

func (s *Server) economicsPage(w http.ResponseWriter, r *http.Request) {
	var d struct {
		AsOf      string `json:"as_of"`
		Currency  string `json:"currency"`
		Quota     int    `json:"free_spaces_per_account"`
		PriceBook []struct {
			Tier       string `json:"tier"`
			Yearly     int64  `json:"yearly_cents"`
			Monthly    *int64 `json:"monthly_cents"`
			PerSeat    bool   `json:"per_seat"`
			PerMember  bool   `json:"per_member"`
			MinMembers int    `json:"min_members"`
		} `json:"price_book"`
		Storage []struct {
			Tier    string  `json:"tier"`
			GB      float64 `json:"gb"`
			PerSeat bool    `json:"per_seat"`
		} `json:"storage_allowances"`
		Rates []struct {
			Input  string `json:"input"`
			Rate   string `json:"rate"`
			Source string `json:"source"`
		} `json:"input_rates"`
		Estimates []struct {
			Plan      string  `json:"plan"`
			Billing   string  `json:"billing"`
			Gross     int64   `json:"gross_year_cents"`
			Net       int64   `json:"net_year_cents"`
			Profile   string  `json:"profile"`
			Cost      int64   `json:"cost_year_cents"`
			Profit    int64   `json:"profit_year_cents"`
			Margin    float64 `json:"margin_pct"`
			BreakEven float64 `json:"break_even_gb"`
		} `json:"estimates"`
	}
	var v economicsView
	if s.readData("economics.json", &d) {
		v.Has, v.AsOf, v.Quota = true, parseWhen(d.AsOf), d.Quota
		cur := d.Currency
		for _, p := range d.PriceBook {
			var price, billing string
			switch {
			case p.PerMember:
				price = money(p.Yearly, cur) + " per member a year, " + money(p.Yearly*int64(p.MinMembers), cur) + " at least"
				billing = "Yearly, the first " + num(p.MinMembers) + " members included"
			case p.PerSeat:
				price, billing = money(p.Yearly, cur)+" per person a year", "Yearly, per person"
			case p.Monthly != nil:
				price, billing = money(*p.Monthly, cur)+" a month or "+money(p.Yearly, cur)+" a year", "Monthly or yearly"
			default:
				price, billing = money(p.Yearly, cur)+" a year", "Yearly"
			}
			v.Prices = append(v.Prices, econRow{[]string{p.Tier, price, billing}})
		}
		for _, st := range d.Storage {
			a := gbText(st.GB)
			if st.PerSeat {
				a += " per person, pooled"
			}
			v.Storage = append(v.Storage, econRow{[]string{st.Tier, a}})
		}
		for _, rt := range d.Rates {
			v.Rates = append(v.Rates, econRow{[]string{rt.Input, rt.Rate, capFirst(rt.Source)}})
		}
		for _, e := range d.Estimates {
			billing := "yearly"
			if e.Billing == "monthly" {
				billing = "monthly"
			}
			v.Estimates = append(v.Estimates, econRow{[]string{e.Plan + ", " + billing, capFirst(e.Profile),
				money(e.Gross, cur), money(e.Net, cur), "About " + money(e.Cost, cur), "About " + money(e.Profit, cur),
				"About " + strconv.FormatFloat(e.Margin, 'f', -1, 64) + "%", "About " + gbText(e.BreakEven)}})
		}
	}
	s.render(w, http.StatusOK, "economics", "Economics, Eleven status", "economics", v)
}

// ---- funding ------------------------------------------------------------------

// waterfallParams are the algorithm's published parameters, read from the
// very waterfall.js the page serves and runs, so the numbers on the page
// can never drift from the code.
type waterfallParams struct {
	Investors, Team, Commons int
	Seasoning, Reserve       int
	CapLow, CapHigh          float64
	OK                       bool
}

var (
	reSplit = regexp.MustCompile(`SPLIT\s*=\s*\{\s*investors:\s*(\d+),\s*team:\s*(\d+),\s*commons:\s*(\d+)`)
	reSeas  = regexp.MustCompile(`DEFAULT_SEASONING_MONTHS\s*=\s*(\d+)`)
	reRes   = regexp.MustCompile(`RESERVE_MONTHS\s*=\s*(\d+)`)
	reCap   = regexp.MustCompile(`CAP_RANGE\s*=\s*\[\s*([\d.]+)\s*,\s*([\d.]+)\s*\]`)
)

func parseWaterfall(src string) waterfallParams {
	var p waterfallParams
	m1, m2, m3, m4 := reSplit.FindStringSubmatch(src), reSeas.FindStringSubmatch(src), reRes.FindStringSubmatch(src), reCap.FindStringSubmatch(src)
	if m1 == nil || m2 == nil || m3 == nil || m4 == nil {
		return p
	}
	p.Investors, p.Team, p.Commons = atoi(m1[1]), atoi(m1[2]), atoi(m1[3])
	p.Seasoning, p.Reserve = atoi(m2[1]), atoi(m3[1])
	p.CapLow, _ = strconv.ParseFloat(m4[1], 64)
	p.CapHigh, _ = strconv.ParseFloat(m4[2], 64)
	p.OK = true
	return p
}

type fundingView struct {
	Has, Adopted bool
	AsOf         time.Time
	Params       waterfallParams
	Series       []econRow
	Notes        []econRow
	Quarters     []econRow
}

func (s *Server) fundingPage(w http.ResponseWriter, r *http.Request) {
	var d struct {
		AsOf    string `json:"as_of"`
		Adopted bool   `json:"adopted"`
		Series  []struct {
			ID        string   `json:"id"`
			Opened    string   `json:"openedAt"`
			Closed    string   `json:"closedAt"`
			Raised    *int64   `json:"raised"`
			Cap       *float64 `json:"capMultiple"`
			Seasoning *int     `json:"seasoningMonths"`
			Algorithm string   `json:"algorithm"`
		} `json:"series"`
		Notes []struct {
			ID        string `json:"id"`
			Series    string `json:"series"`
			Principal int64  `json:"principal"`
			Remaining int64  `json:"remainingCap"`
		} `json:"notes"`
		Quarters []struct {
			ID       string `json:"id"`
			Revenue  int64  `json:"revenue"`
			Costs    int64  `json:"costs"`
			Reserve  int64  `json:"reserveTopUp"`
			Team     int64  `json:"teamPool"`
			Commons  int64  `json:"commonsPool"`
			Payments []struct {
				Amount int64 `json:"amount"`
			} `json:"payments"`
		} `json:"quarters"`
	}
	var v fundingView
	if src, err := fs.ReadFile(s.web, "waterfall.js"); err == nil {
		v.Params = parseWaterfall(string(src))
	}
	or := func(s string) string {
		if s == "" {
			return "Not yet"
		}
		return s
	}
	if s.readData("funding.json", &d) {
		v.Has, v.Adopted, v.AsOf = true, d.Adopted, parseWhen(d.AsOf)
		for _, sr := range d.Series {
			raised, cap, seas := "Not yet", "", ""
			if sr.Raised != nil {
				raised = moneyWhole(*sr.Raised, "eur")
			}
			c := 2.0
			if sr.Cap != nil {
				c = *sr.Cap
			}
			cap = strconv.FormatFloat(c, 'f', 1, 64) + "×"
			m := v.Params.Seasoning
			if sr.Seasoning != nil {
				m = *sr.Seasoning
			}
			seas = count(m, "month", "months")
			v.Series = append(v.Series, econRow{[]string{sr.ID, or(sr.Opened), or(sr.Closed), raised, cap, seas, or(sr.Algorithm)}})
		}
		for _, n := range d.Notes {
			v.Notes = append(v.Notes, econRow{[]string{n.ID, n.Series, moneyWhole(n.Principal, "eur"), moneyWhole(n.Remaining, "eur")}})
		}
		for _, q := range d.Quarters {
			var paid int64
			for _, p := range q.Payments {
				paid += p.Amount
			}
			v.Quarters = append(v.Quarters, econRow{[]string{q.ID, moneyWhole(q.Revenue, "eur"), moneyWhole(q.Costs, "eur"), moneyWhole(q.Reserve, "eur"),
				moneyWhole(paid, "eur"), moneyWhole(q.Team, "eur"), moneyWhole(q.Commons, "eur")}})
		}
	}
	s.render(w, http.StatusOK, "funding", "Investing, Eleven status", "funding", v)
}
