package admin

import (
	"bytes"
	"log"
	"net/http"
)

// 🤖 The pages are server-rendered html/template inside Fiesta's sidebar
// shell (web/static/fiesta, unedited release files). On a phone the same
// markup is a list of sections, a page, and a page under that, with one row
// at the top that goes up a level.

// navItem is one section in the sidebar.
type navItem struct{ ID, Path, Name string }

var nav = []navItem{{"overview", "/overview", "Overview"}}

// view is what the shell needs around a page's own content (Data).
type view struct {
	Title    string
	Section  string // the nav item this page is, or sits under
	Index    bool   // "/": on a phone, the list of sections
	UpPath   string // where the phone's top row goes, and what it says
	UpName   string
	Nav      []navItem
	Operator operator
	Data     any
}

func (s *server) render(w http.ResponseWriter, name string, data any) {
	var b bytes.Buffer
	if err := s.pages.ExecuteTemplate(&b, name, data); err != nil {
		log.Printf("admin: render %s: %v", name, err)
		http.Error(w, "Something went wrong.", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	_, _ = w.Write(b.Bytes())
}

// show renders a page inside the shell.
func (s *server) show(w http.ResponseWriter, name string, v view) {
	v.Nav = nav
	if v.UpPath == "" {
		v.UpPath, v.UpName = "/", "Sections"
	}
	s.render(w, name, v)
}

func (s *server) signinPage(w http.ResponseWriter, r *http.Request) {
	s.render(w, "signin.html", map[string]any{"Next": localPath(r.URL.Query().Get("next"))})
}

func (s *server) joinPage(w http.ResponseWriter, _ *http.Request) { s.render(w, "join.html", nil) }

func (s *server) overview(w http.ResponseWriter, r *http.Request, op operator) {
	s.show(w, "overview.html", view{Title: "Overview", Section: "overview", Index: r.URL.Path == "/", Operator: op})
}
