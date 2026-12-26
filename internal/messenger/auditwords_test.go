package messenger

import (
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"testing"
)

// 🤖 An action the page has no words for is shown as the server's own code
// ("join.auto"). So this reads every action this package can write to the
// audit log out of its source, and looks for each in the page's list.

// wordless are the ones waiting for words from a copy review. Only ever take
// from this list.
var wordless = []string{"join.auto", "joinlink.approval.auto", "joinlink.approval.manual"}

func TestEveryAuditedActionHasWords(t *testing.T) {
	deeds := jsKeys(t, "DEEDS")
	written := auditedActions(t)
	for action, where := range written {
		switch has := slices.Contains(deeds, action); {
		case has && slices.Contains(wordless, action):
			t.Errorf("%s has words now: take it out of wordless", action)
		case !has && !slices.Contains(wordless, action):
			t.Errorf("%s: %q has no words in DEEDS (web/static/adminreportwords.js), so an admin would see the code. New words go through copy review", where, action)
		}
	}
	for _, action := range append(slices.Clone(deeds), wordless...) {
		if written[action] == "" {
			t.Errorf("%q is never written any more", action)
		}
	}
}

func TestEveryReportOutcomeHasWords(t *testing.T) {
	outcomes, taken := jsKeys(t, "OUTCOMES"), []string{}
	_, files := source(t)
	for _, file := range files {
		for _, decl := range file.Decls {
			fn, ok := decl.(*ast.FuncDecl)
			if !ok || fn.Name.Name != "resolveReportHandler" {
				continue
			}
			ast.Inspect(fn, func(n ast.Node) bool {
				if c, ok := n.(*ast.CaseClause); ok {
					for _, e := range c.List {
						taken = append(taken, text(e))
					}
				}
				return true
			})
		}
	}
	slices.Sort(outcomes)
	slices.Sort(taken)
	if len(taken) == 0 || !slices.Equal(outcomes, taken) {
		t.Errorf("a report can be closed as %q, and OUTCOMES has words for %q", taken, outcomes)
	}
}

// jsKeys is the names in one of the lists in adminreportwords.js.
func jsKeys(t *testing.T, list string) (keys []string) {
	t.Helper()
	src, err := os.ReadFile("../../web/static/adminreportwords.js")
	if err != nil {
		t.Fatal(err)
	}
	_, rest, ok := strings.Cut(string(src), "const "+list+" = {")
	body, _, ended := strings.Cut(rest, "\n};")
	for _, m := range regexp.MustCompile(`(?m)^\s*"?([\w.]+)"?: "`).FindAllStringSubmatch(body, -1) {
		keys = append(keys, m[1])
	}
	if !ok || !ended || len(keys) == 0 {
		t.Fatalf("%s isn't in adminreportwords.js the way it was", list)
	}
	return keys
}

func source(t *testing.T) (*token.FileSet, []*ast.File) {
	t.Helper()
	paths, _ := filepath.Glob("*.go")
	fset, files := token.NewFileSet(), []*ast.File{}
	for _, path := range paths {
		if strings.HasSuffix(path, "_test.go") {
			continue
		}
		file, err := parser.ParseFile(fset, path, nil, 0)
		if err != nil {
			t.Fatal(err)
		}
		files = append(files, file)
	}
	return fset, files
}

// auditedActions is every action that can be written, and where from. The two
// ways to write one: addAudit, and an INSERT that's part of a transaction.
func auditedActions(t *testing.T) map[string]string {
	fset, files := source(t)
	found := map[string]string{}
	for _, file := range files {
		for _, decl := range file.Decls {
			fn, ok := decl.(*ast.FuncDecl)
			if !ok || fn.Name.Name == "addAudit" {
				continue
			}
			ast.Inspect(fn, func(n ast.Node) bool {
				call, ok := n.(*ast.CallExpr)
				if !ok {
					return true
				}
				var action ast.Expr
				if sel, ok := call.Fun.(*ast.SelectorExpr); ok && sel.Sel.Name == "addAudit" {
					action = call.Args[1]
				} else if i := slices.IndexFunc(call.Args, func(e ast.Expr) bool { return strings.HasPrefix(text(e), "INSERT INTO audit_log(") }); i >= 0 {
					_, cols, _ := strings.Cut(text(call.Args[i]), "(")
					cols, _, _ = strings.Cut(cols, ")")
					action = call.Args[i+1+slices.Index(strings.Split(cols, ", "), "action")]
				} else {
					return true
				}
				where := fset.Position(call.Pos()).String()
				values := valuesOf(action, fn, files)
				if len(values) == 0 {
					t.Errorf("%s: can't tell which action this writes; teach valuesOf to read it", where)
				}
				for _, v := range values {
					found[v] = where
				}
				return true
			})
		}
	}
	return found
}

// valuesOf is every text an expression can be: one written out, a variable's,
// a field's, or two of those joined.
func valuesOf(e ast.Expr, fn ast.Node, files []*ast.File) (out []string) {
	switch e := e.(type) {
	case *ast.BasicLit:
		return []string{text(e)}
	case *ast.BinaryExpr:
		for _, a := range valuesOf(e.X, fn, files) {
			for _, b := range valuesOf(e.Y, fn, files) {
				out = append(out, a+b)
			}
		}
	case *ast.Ident: // what it's given in the same function
		ast.Inspect(fn, func(n ast.Node) bool {
			if as, ok := n.(*ast.AssignStmt); ok && len(as.Lhs) == len(as.Rhs) {
				for i, l := range as.Lhs {
					if id, ok := l.(*ast.Ident); ok && id.Name == e.Name {
						out = append(out, valuesOf(as.Rhs[i], fn, files)...)
					}
				}
			}
			return true
		})
	case *ast.SelectorExpr: // what a field of that name is compared with anywhere
		for _, file := range files {
			ast.Inspect(file, func(n ast.Node) bool {
				if b, ok := n.(*ast.BinaryExpr); ok && (b.Op == token.EQL || b.Op == token.NEQ) && text(b.Y) != "" {
					x := b.X
					if star, ok := x.(*ast.StarExpr); ok {
						x = star.X
					}
					if f, ok := x.(*ast.SelectorExpr); ok && f.Sel.Name == e.Sel.Name && !slices.Contains(out, text(b.Y)) {
						out = append(out, text(b.Y))
					}
				}
				return true
			})
		}
	}
	return out
}

// text is what a written-out string says, or "".
func text(e ast.Expr) string {
	lit, ok := e.(*ast.BasicLit)
	if !ok || lit.Kind != token.STRING {
		return ""
	}
	s, _ := strconv.Unquote(lit.Value)
	return s
}
