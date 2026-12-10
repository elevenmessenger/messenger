// Package envvar reads configuration from environment variables with
// fallbacks.
package envvar

import (
	"os"
	"strconv"
)

// 🤖 Or returns the value of key, or fallback when it is unset or empty.
func Or(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

// Int reads an integer env var, falling back on absent or malformed values.
func Int(key string, def int) int {
	if v := os.Getenv(key); v != "" {
		if n, err := strconv.Atoi(v); err == nil {
			return n
		}
	}
	return def
}
