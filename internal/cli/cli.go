// Package cli holds the small helpers lchat's subcommands share.
package cli

import (
	"flag"
	"fmt"
	"os"
	"strings"
)

// Die prints a formatted message to stderr and exits 1.
func Die(format string, a ...any) {
	fmt.Fprintf(os.Stderr, format+"\n", a...)
	os.Exit(1)
}

// ReorderFlagsFirst moves positional args after all flags so the stdlib flag
// parser (which stops at the first positional) still sees every flag — letting
// `add-instance <host> --flag v` work as naturally as `--flag v <host>`.
func ReorderFlagsFirst(fs *flag.FlagSet, args []string) []string {
	var flags, positional []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			positional = append(positional, args[i+1:]...)
			break
		}
		if len(a) > 1 && a[0] == '-' {
			flags = append(flags, a)
			name := strings.TrimLeft(a, "-")
			if strings.IndexByte(name, '=') >= 0 {
				continue // --flag=value carries its own value
			}
			f := fs.Lookup(name)
			if f == nil {
				continue // unknown flag; let Parse report it
			}
			if bf, ok := f.Value.(interface{ IsBoolFlag() bool }); ok && bf.IsBoolFlag() {
				continue // bool flag takes no value
			}
			// Pull the value along, unless the next token is itself a flag (a
			// missing value) — let Parse report that rather than silently eating it.
			if i+1 < len(args) && !(len(args[i+1]) > 1 && args[i+1][0] == '-') {
				i++
				flags = append(flags, args[i])
			}
			continue
		}
		positional = append(positional, a)
	}
	return append(flags, positional...)
}
