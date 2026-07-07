package bot

import (
	"os"
	"regexp"
	"strings"
	"testing"
)

// A small valid member app, the shape the guide teaches.
const validAppSource = `
import { defineApp, addItem, removeItem } from "../apps.js";

export const app = defineApp({
  name: "notes",
  title: "Notes",
  glyph: "📝",
  initialState: () => ({ items: [] }),
  events: {
    "notes.add": (s, e) => (e.id && e.text ? { items: addItem(s.items, { id: e.id, text: e.text }) } : s),
    "notes.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },
  render(state, el, ctx) {
    const items = (state && state.items) || [];
    for (const it of items) {
      const row = document.createElement("div");
      row.textContent = it.text;
      el.appendChild(row);
    }
  },
});
`

func TestValidateMemberAppSource(t *testing.T) {
	types, problems := validateMemberAppSource("notes", validAppSource)
	if len(problems) != 0 {
		t.Fatalf("valid app rejected: %v", problems)
	}
	if len(types) != 2 || types[0] != "notes.add" || types[1] != "notes.remove" {
		t.Fatalf("bad types: %v", types)
	}

	cases := []struct {
		name string
		src  string
		want string // substring of a problem
	}{
		{"network", strings.Replace(validAppSource, "document.createElement", "fetch(x); document.createElement", 1), "fetch"},
		{"storage", strings.Replace(validAppSource, "document.createElement", "localStorage.x; document.createElement", 1), "localStorage"},
		{"innerHTML", strings.Replace(validAppSource, "row.textContent = it.text", "row.innerHTML = it.text", 1), "innerHTML"},
		{"bad import", strings.Replace(validAppSource, `"../apps.js"`, `"../format.js"`, 1), "only \"../apps.js\""},
		{"bad import name", strings.Replace(validAppSource, "addItem,", "foldEvent, addItem,", 1), "not an allowed import"},
		{"dynamic import", strings.Replace(validAppSource, "render(state, el, ctx) {", "render(state, el, ctx) { import(\"https://x\");", 1), "../apps.js"},
		{"two defineApps", validAppSource + "\ndefineApp({});", "exactly once"},
		{"wrong name", strings.Replace(validAppSource, `name: "notes"`, `name: "other"`, 1), "name field"},
		{"setInterval", strings.Replace(validAppSource, "document.createElement", "setInterval(f, 100); document.createElement", 1), "ctx.interval"},
	}
	for _, c := range cases {
		_, problems := validateMemberAppSource("notes", c.src)
		found := false
		for _, p := range problems {
			if strings.Contains(p, c.want) {
				found = true
			}
		}
		if !found {
			t.Errorf("%s: want a problem containing %q, got %v", c.name, c.want, problems)
		}
	}

	// Prose in comments/strings must not trip the token scan.
	commented := strings.Replace(validAppSource, "export const app",
		"// never call fetch( or use localStorage or innerHTML\nconst note = \"fetch( localStorage innerHTML import \";\nexport const app", 1)
	if _, problems := validateMemberAppSource("notes", commented); len(problems) != 0 {
		t.Errorf("comment/string mentions tripped the scan: %v", problems)
	}

	// Boundary-aware forbidden scan: legitimate identifiers that merely CONTAIN
	// a forbidden token as a substring must NOT be flagged (regression for the
	// substring-match false positive).
	for _, ident := range []string{
		"const x = refetchList();",
		"function prefetch() {}",
		"const r = retrieval(q);",
		"const m = medieval(y);",
	} {
		clean := strings.Replace(validAppSource, "render(state, el, ctx) {", "render(state, el, ctx) { "+ident, 1)
		if _, problems := validateMemberAppSource("notes", clean); len(problems) != 0 {
			t.Errorf("legit identifier %q false-tripped the forbidden scan: %v", ident, problems)
		}
	}

	// A camelCase (uppercase-tail) event type must be CAUGHT, not silently
	// dropped — otherwise the manifest ships a subset and that event is dead.
	camel := strings.Replace(validAppSource, `"notes.remove"`, `"notes.markDone"`, 2)
	camelTypes, camelProblems := validateMemberAppSource("notes", camel)
	if !hasProblem(camelProblems, "markDone") {
		t.Errorf("camelCase type not flagged: types=%v problems=%v", camelTypes, camelProblems)
	}

	// Unsupported export forms the sandbox transform rejects must be caught here.
	starExport := strings.Replace(validAppSource, "export const app", `export * from "../apps.js";\nexport const app`, 1)
	if _, problems := validateMemberAppSource("notes", starExport); !hasProblem(problems, "export") {
		t.Errorf("`export *` not flagged: %v", problems)
	}

	// An unrelated earlier `name:` field must not shadow the real one.
	withOtherName := strings.Replace(validAppSource, "initialState: () => ({ items: [] }),",
		`initialState: () => ({ items: [], config: { name: "health" } }),`, 1)
	if _, problems := validateMemberAppSource("notes", withOtherName); hasProblem(problems, "name field") {
		t.Errorf("unrelated name: field false-rejected the correct app name: %v", problems)
	}
}

func hasProblem(problems []string, sub string) bool {
	for _, p := range problems {
		if strings.Contains(p, sub) {
			return true
		}
	}
	return false
}

func TestParseAppBuildReq(t *testing.T) {
	good := map[string]any{"name": "habits", "title": "Habit Tracker", "glyph": "🌱", "spec": "track habits"}
	if _, err := parseAppBuildReq(good); err != nil {
		t.Fatalf("good req rejected: %v", err)
	}
	bad := []map[string]any{
		{"name": "Habits", "title": "T", "glyph": "🌱", "spec": "s"},   // uppercase name
		{"name": "9habits", "title": "T", "glyph": "🌱", "spec": "s"},  // starts with digit
		{"name": "habits", "title": "", "glyph": "🌱", "spec": "s"},    // empty title
		{"name": "habits", "title": "T", "glyph": "", "spec": "s"},     // empty glyph
		{"name": "habits", "title": "T", "glyph": "🌱", "spec": ""},    // empty spec
		{"name": "habits", "title": "T", "glyph": "🌱", "spec": "s", "app_id": "NO"}, // bad app_id
	}
	for i, in := range bad {
		if _, err := parseAppBuildReq(in); err == nil {
			t.Errorf("bad req %d accepted", i)
		}
	}
}

func TestExtractCodeBlock(t *testing.T) {
	if got := extractCodeBlock("```js\nconst a = 1;\n```"); got != "const a = 1;" {
		t.Fatalf("js fence: %q", got)
	}
	if got := extractCodeBlock("prose\n```\nshort\n```\nmore\n```javascript\na much longer block wins\n```"); got != "a much longer block wins" {
		t.Fatalf("largest block: %q", got)
	}
	if got := extractCodeBlock("no fence at all"); got != "" {
		t.Fatalf("no fence: %q", got)
	}
}

// TestAppImportsMatchSandbox pins the Go validator's allowed-import list to
// the sandbox runtime's ALLOWED_IMPORTS (web/static/sandbox-frame.js) — the
// same drift-proofing pattern as TestCommandsMatchJS. If the sandbox SDK
// grows an export, both sides update in the same PR or this fails.
func TestAppImportsMatchSandbox(t *testing.T) {
	raw, err := os.ReadFile("../../web/static/sandbox-frame.js")
	if err != nil {
		t.Fatal(err)
	}
	m := regexp.MustCompile(`(?s)export const ALLOWED_IMPORTS = \[(.*?)\]`).FindSubmatch(raw)
	if m == nil {
		t.Fatal("ALLOWED_IMPORTS not found in sandbox-frame.js")
	}
	var js []string
	for _, im := range regexp.MustCompile(`"([^"]+)"`).FindAllStringSubmatch(string(m[1]), -1) {
		js = append(js, im[1])
	}
	if len(js) != len(allowedAppImports) {
		t.Fatalf("sandbox allows %d imports, Go validator %d", len(js), len(allowedAppImports))
	}
	for i := range js {
		if js[i] != allowedAppImports[i] {
			t.Errorf("import %d: sandbox %q, validator %q", i, js[i], allowedAppImports[i])
		}
	}
}

func TestStripJS(t *testing.T) {
	src := `const a = "fetch("; // fetch( in comment
/* fetch( in block */ const b = ` + "`fetch(${x}`" + `; real(a);`
	out := stripJS(src)
	if strings.Contains(out, "fetch(") {
		t.Fatalf("strings/comments leaked: %q", out)
	}
	if !strings.Contains(out, "real(a)") {
		t.Fatalf("code lost: %q", out)
	}
}
