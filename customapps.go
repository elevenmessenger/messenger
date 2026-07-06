package main

// Custom mini-apps: serve app modules that are NOT compiled into the binary.
// An operator points LCHAT_APPS_DIR at a directory of *.js files and each is
// served at /static/apps-custom/<name>.js; the client discovers them via the
// /api/apps manifest at boot and dynamic-imports each one (see shell.js).
//
// The URL sits exactly ONE path segment below /static/ on purpose: a custom
// app's relative `import { defineApp } from "../apps.js"` then resolves to
// /static/apps.js, so a custom app is byte-for-byte the same shape as a
// compiled-in app — same imports, same framework, no build step.
//
// Trust model: app code is CODE the operator chose to ship, not user content —
// the compiled-in apps are served in the clear the same way, so this adds no
// new exposure class. The manifest and the modules are served ungated, like
// the static shell itself: they reveal only app names, comparable to the
// plaintext instance branding (group name / server avatar).

import (
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

// customAppFile accepts only clean base names ("kanban.js") — lowercase
// letters, digits, and dashes. Anything else (dots, slashes, uppercase) 404s,
// which is also the path-traversal guard: a name that matches can't escape the
// directory.
var customAppFile = regexp.MustCompile(`^[a-z0-9-]+\.js$`)

// customAppNames lists the sideloaded app names (without ".js") in appsDir,
// sorted. Only top-level regular files with valid names count; an unset dir or
// an unreadable one is just "no custom apps".
func (s *Server) customAppNames() []string {
	if s.appsDir == "" {
		return nil
	}
	entries, err := os.ReadDir(s.appsDir)
	if err != nil {
		return nil
	}
	names := []string{}
	for _, e := range entries {
		if !e.Type().IsRegular() || !customAppFile.MatchString(e.Name()) {
			continue
		}
		names = append(names, strings.TrimSuffix(e.Name(), ".js"))
	}
	sort.Strings(names)
	return names
}

// getCustomApps serves the /api/apps manifest the client loads at boot. Always
// a list (empty when nothing is sideloaded), never an error — a client must be
// able to treat "no custom apps" and "feature unused" identically.
func (s *Server) getCustomApps(w http.ResponseWriter, r *http.Request) {
	apps := []map[string]string{}
	for _, name := range s.customAppNames() {
		apps = append(apps, map[string]string{
			"name": name,
			"url":  "/static/apps-custom/" + name + ".js",
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{"apps": apps})
}

// serveCustomApp serves one sideloaded module. The name is validated against
// the same strict pattern the manifest uses — everything else 404s, so the
// handler can never read outside appsDir.
func (s *Server) serveCustomApp(w http.ResponseWriter, r *http.Request) {
	name := r.PathValue("name")
	if s.appsDir == "" || !customAppFile.MatchString(name) {
		http.NotFound(w, r)
		return
	}
	b, err := os.ReadFile(filepath.Join(s.appsDir, name))
	if err != nil {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
	w.Write(b)
}
