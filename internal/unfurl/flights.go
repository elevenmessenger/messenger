package unfurl

import (
	"sync"
	"time"
)

// Flights runs at most one fetch per URL+language at a time. Concurrent
// callers WAIT for that fetch and get its result — answering them with an
// empty stub instead is why a recipient (whose render of a just-posted link
// races the poster's synchronous fetch) never saw a card the poster did. The
// wait is bounded by Fetch's timeout. The zero value is ready to use.
type Flights struct{ m sync.Map }

// flight is one in-progress fetch; waiters block on done and share pv.
type flight struct {
	done chan struct{}
	pv   Preview
}

// FetchAndStore fetches norm (an already-normalised URL) for lang, passes
// the card to store, and returns it. A failed fetch yields a not-OK card,
// which is stored too so the miss is cached.
func (fs *Flights) FetchAndStore(norm, lang string, store func(Preview)) Preview {
	key := CacheKey(lang, norm)
	f := &flight{done: make(chan struct{})}
	if cur, busy := fs.m.LoadOrStore(key, f); busy {
		other := cur.(*flight)
		<-other.done
		return other.pv
	}
	defer func() {
		fs.m.Delete(key)
		close(f.done)
	}()

	pv, err := Fetch(norm, lang)
	if err != nil {
		pv = Preview{URL: norm, OK: false}
	}
	pv.URL = norm
	pv.FetchedAt = time.Now().Unix()
	store(pv)
	f.pv = pv
	return pv
}
