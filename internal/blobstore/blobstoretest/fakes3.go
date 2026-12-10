// Package blobstoretest provides an in-memory S3 for testing
// lchat/internal/blobstore's S3 store and the code built on it.
package blobstoretest

import (
	"fmt"
	"io"
	"net/http"
	"strconv"
	"sync"
	"time"
)

// FakeS3 is just enough S3 for the store: path-style PUT/HEAD/GET(+Range)/
// DELETE over an in-memory map, counting requests per verb so tests can pin
// the request economy (#836's lesson: requests ARE the bill).
type FakeS3 struct {
	mu      sync.Mutex
	objects map[string][]byte // full path-style key: /bucket/prefix/id
	gets    int
	puts    int
	heads   int
}

// ServeHTTP answers one S3 request.
func (f *FakeS3) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	switch r.Method {
	case http.MethodPut:
		f.puts++
		b, _ := io.ReadAll(r.Body)
		f.objects[r.URL.Path] = b
		w.WriteHeader(http.StatusOK)
	case http.MethodHead:
		f.heads++
		b, ok := f.objects[r.URL.Path]
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.Header().Set("Content-Length", strconv.Itoa(len(b)))
		w.Header().Set("Last-Modified", time.Now().UTC().Format(http.TimeFormat))
		w.WriteHeader(http.StatusOK)
	case http.MethodGet:
		f.gets++
		b, ok := f.objects[r.URL.Path]
		if !ok {
			w.Header().Set("Content-Type", "application/xml")
			w.WriteHeader(http.StatusNotFound)
			fmt.Fprint(w, `<Error><Code>NoSuchKey</Code></Error>`)
			return
		}
		if rng := r.Header.Get("Range"); rng != "" {
			var start, end int
			if _, err := fmt.Sscanf(rng, "bytes=%d-%d", &start, &end); err == nil {
				if end >= len(b) {
					end = len(b) - 1
				}
				w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, len(b)))
				w.WriteHeader(http.StatusPartialContent)
				w.Write(b[start : end+1])
				return
			}
		}
		w.Write(b)
	case http.MethodDelete:
		delete(f.objects, r.URL.Path)
		w.WriteHeader(http.StatusNoContent)
	default:
		w.WriteHeader(http.StatusNotImplemented)
	}
}

// NewFakeS3 returns an empty fake. Serve it with httptest.NewServer(f).
func NewFakeS3() *FakeS3 { return &FakeS3{objects: map[string][]byte{}} }

// Gets, Puts and Heads count the requests served so far, per verb.
func (f *FakeS3) Gets() int  { f.mu.Lock(); defer f.mu.Unlock(); return f.gets }
func (f *FakeS3) Puts() int  { f.mu.Lock(); defer f.mu.Unlock(); return f.puts }
func (f *FakeS3) Heads() int { f.mu.Lock(); defer f.mu.Unlock(); return f.heads }

// Object returns the bytes stored at a full path-style key
// (/bucket/prefix/id).
func (f *FakeS3) Object(key string) ([]byte, bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	b, ok := f.objects[key]
	return b, ok
}

// Keys lists every stored path-style key.
func (f *FakeS3) Keys() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := make([]string, 0, len(f.objects))
	for k := range f.objects {
		out = append(out, k)
	}
	return out
}

// SetObject stores b at key directly, as if another writer had put it there
// (or the bucket's bytes had rotted).
func (f *FakeS3) SetObject(key string, b []byte) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.objects[key] = b
}

// DeleteObject removes key directly, as if it had been lost.
func (f *FakeS3) DeleteObject(key string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	delete(f.objects, key)
}
