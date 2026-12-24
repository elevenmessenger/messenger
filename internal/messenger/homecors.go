package messenger

import "net/http"

// 🤖 allowHome lets this space's home page, which runs on a different origin,
// read the answer straight from the browser. Home's own server is never in the
// middle, so it stays blind to which spaces someone holds. Only for reads that
// say nothing a stranger with the address, or the caller's own token, couldn't
// already see: getMe, and the public half of getGroup.
func (s *Server) allowHome(w http.ResponseWriter, r *http.Request) {
	w.Header().Add("Vary", "Origin")
	if o := r.Header.Get("Origin"); o != "" && o == s.homeOrigin {
		w.Header().Set("Access-Control-Allow-Origin", o)
	}
}
