package main

// 🤖 buildVersion is the build id stamped at link time
// (`go build -ldflags "-X main.buildVersion=<sha>"`, deploy/build-linux.sh).
// GET /healthz answers "ok <build>", which is the shape Carloku's
// --build-probe reads: `ops carloku deploy` and `carlos deploy` watch it to
// prove the NEW process is serving, not just that the release was adopted.
var buildVersion = "dev"
