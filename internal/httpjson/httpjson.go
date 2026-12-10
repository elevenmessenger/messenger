// Package httpjson writes JSON HTTP responses.
package httpjson

import (
	"encoding/json"
	"net/http"
)

// 🤖 Write sends v as a JSON body with the given status.
func Write(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

// Error sends {"error": msg} with the given status, the shape every lchat
// client reads a failure from.
func Error(w http.ResponseWriter, status int, msg string) {
	Write(w, status, map[string]any{"error": msg})
}

// Coded is the coded error shape: a stable machine code plus a human message,
// so callers never parse message strings.
type Coded struct {
	Code    string `json:"error"`
	Message string `json:"message"`
}

// ErrorCode sends a Coded error with the given status.
func ErrorCode(w http.ResponseWriter, status int, code, msg string) {
	Write(w, status, Coded{Code: code, Message: msg})
}
